#!/usr/bin/env python3
"""Prove `Scripts/check-locale-labels-json.py` can fail — on a claim, not only on a mismatch.

The guard's older job was "the JSON equals the Swift". Its job now is "every claim the JSON makes
about a string is backed by a record that SAW that string". Each case plants one way that backing
can be missing, wrong, or merely well-formed, and requires the guard to name it. The load-bearing
cases are 4 and 11: a provenance block whose record exists, matches the locale, has a real date,
and contains the variant in `observed` — and whose record never observed the string. That is the
shape an outside review showed the earlier guard accepting, and it is three strings with a fourth
string pointing at an unrelated object.
"""
import importlib.util
import json
import subprocess
import os
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent


def load(name, filename):
    spec = importlib.util.spec_from_file_location(name, HERE / filename)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


guard = load("locale_labels_guard", "check-locale-labels-json.py")
labels = load("locale_labels", "locale_labels.py")

LOCALES = ("en-US", "ko-KR", "ja-JP")
VALUES = ("measured", "identifier", "unmeasured", "retired")
D = "2026-09-05"


def _ledger(records):
    """A temp observations dir. `records` is {id: (locale, [row dicts])} — rows are element-shaped
    readings, because a sighting is an element and an attribute, not a string in a blob.

    A third element names the record's `surface`, which is the coarsest thing an `evidence_scope`
    constrains: a census is taken of one surface at a time, so which one it was is evidence about
    which element it can possibly have seen."""
    d = Path(tempfile.mkdtemp())
    for rid, spec in records.items():
        locale, rows = spec[0], spec[1]
        doc = {"id": rid, "date": D, "host": {"locale": locale},
               "observations": [{"what": "census", "rows": rows}]}
        if len(spec) > 2:
            doc["surface"] = spec[2]
        (d / f"{rid}.json").write_text(json.dumps(doc, ensure_ascii=False), encoding="utf-8")
    return str(d)


def _row(role, **attrs):
    r = {"role": role, "title": None, "description": None, "help": None, "value": None,
         "identifier": None, "path": None}
    r.update(attrs)
    return r


def _entry(variants, provenance=None, coverage=None, cites=None, roles=None, idents=None,
           canonical="input slot", declared=("AXButton",), retired=None, attrs=None, absent=None,
           match="contains", reads=("title", "description", "help", "value", "identifier")):
    e = {"canonical": canonical, "variants": variants, "rationale": "r", "match": match}
    if reads:
        e["reads"] = list(reads)
    if declared:
        e["roles"] = list(declared)
    if retired:
        e["retired"] = retired
    if provenance is not None:
        e["provenance"] = provenance
    e["coverage"] = coverage if coverage is not None else {loc: "unmeasured" for loc in LOCALES}
    if cites:
        e["coverage_records"] = cites
    if roles:
        e["coverage_roles"] = roles
    if idents:
        e["coverage_identifiers"] = idents
    if attrs:
        e["coverage_attributes"] = attrs
    if absent:
        e["coverage_absent"] = absent
    return e


def _prov(record="2026-09-05-ko", locale="ko-KR", observed="입력 슬롯. 채널 스트립 입력 소스", date=D,
          role="AXButton", attribute="help", match="contains"):
    b = {"record": record, "locale": locale, "observed": observed, "date": date}
    if match:
        b["match"] = match
    if role:
        b["role"] = role
    if attribute:
        b["attribute"] = attribute
    return b


def main():
    failures = []

    ran = [0]

    def case(name, condition, detail):
        # Counted here rather than written into the closing line. The closing line used to carry a
        # literal, and it was wrong the first time a case was added without editing it — a self-test
        # whose own summary is unverified is the thing this file exists to argue against.
        ran[0] += 1
        if not condition:
            failures.append(f"{name}: {detail}")

    catalog = labels.load_json()
    bounce = catalog["labels"]["midiCommandBounceInPlace"]
    current = catalog["logic"]
    rows = labels.measured_command_rows(bounce, current)
    case("a measured German command keeps its nonbreaking space",
         rows.get("de-DE", "").endswith("\u00a0…"), rows)
    for change in ({"record_sha256": "0" * 64}, {"locale": "zz-ZZ"}, {"role": "AXSearchField"}):
        altered = {text: {**reading, **change} for text, reading in bounce["provenance"].items()}
        result = labels.measured_command_rows({**bounce, "provenance": altered}, current)
        case(f"command rows refuse an invalid reading {change}", not result, result)
    case("a different Logic build has no measured dialog rows",
         not labels.measured_command_rows(bounce, {**current, "build": "other"}), rows)

    guard.OBS = _ledger({
        "2026-09-05-ko":       ("ko-KR", [_row("AXButton", help="입력 슬롯. 채널 스트립 입력 소스", description="입력 1"),
                                          _row("AXMenuBarItem", title="편집"),
                                          _row("AXMenuButton", title="편집", identifier="markerEdit:")]),
        "2026-09-05-ja":       ("ja-JP", [_row("AXButton", help="入力スロット")]),
        "2026-09-05-ko-blind": ("ko-KR", [_row("AXStaticText", value="something with_input and an L in it")]),
        "2026-09-05-en":       ("en-US", [_row("AXMenuItem", title="Export")]),
    })
    U = {loc: "unmeasured" for loc in LOCALES}
    ko_measured = dict(U, **{"ko-KR": "measured"})

    # Not a real label, so the Swift can never speak about it: these cases test the declared mode.
    # `inputSlotHelpKeyword` served until the product read it with `containsAny` directly (#291 R2),
    # and every case that declares `exact` then failed on the derived mode instead.
    def pp(e): return guard.provenance_problems("syntheticUnderivedLabel", e)
    def cp(e, name="syntheticUnderivedLabel"): return guard.coverage_problems(name, e, LOCALES, VALUES)

    # 1. A fully backed entry: the record has an AXButton whose help carried the keyword.
    e = _entry(["입력 슬롯"], {"입력 슬롯": _prov()}, ko_measured,
               cites={"ko-KR": "2026-09-05-ko"}, roles={"ko-KR": "AXButton"})
    case("clean entry", pp(e) == [] and cp(e) == [], pp(e) + cp(e))

    # 2-4. Referential integrity: the record must exist, match the locale, and match the date.
    case("missing record", any("not in docs/observations" in x
         for x in pp(_entry(["입력 슬롯"], {"입력 슬롯": _prov(record="nope")}, ko_measured))), "")
    case("locale mismatch", any("measured in 'ja-JP'" in x
         for x in pp(_entry(["입력 슬롯"], {"입력 슬롯": _prov(record="2026-09-05-ja")}, ko_measured))), "")
    case("date mismatch", any("dated" in x
         for x in pp(_entry(["입력 슬롯"], {"입력 슬롯": _prov(date="2026-09-01")}, ko_measured))), "")

    # 5. THE BLOB ATTACK, in its two halves. The old rule searched json.dumps(observations), so a
    #    KEY name satisfied a variant and a letter inside a word satisfied a canonical. Keys are no
    #    longer searched at all, and an exact-matched label is not satisfied by a longer string.
    #
    #    What IS accepted, deliberately: a contains-matched label found inside a longer VALUE. The
    #    product reads those sets with `containsAny` and would match the same string, so refusing it
    #    here would make the guard stricter than the thing it documents.
    guard.OBS = _ledger({"2026-09-05-k": ("ko-KR", [_row("AXStaticText", with_input="x", value="unrelated")])})
    keyed = _entry(["input"], {"input": _prov(record="2026-09-05-k", observed="with_input",
                                              role="AXStaticText", attribute="value", match="contains")}, U,
                   declared=("AXStaticText",))
    case("a KEY is not a sighting",
         any("carried it" in x for x in guard.provenance_problems("nonInsertButtonText", keyed)),
         guard.provenance_problems("nonInsertButtonText", keyed))

    guard.OBS = _ledger({"2026-09-05-l": ("ko-KR", [_row("AXStaticText", value="an L in it")])})
    ell = _entry(["L"], {"L": _prov(record="2026-09-05-l", observed="an L in it",
                                    role="AXStaticText", attribute="value", match="exact")}, U,
                 declared=("AXStaticText",), match="exact")
    case("a letter inside a word is not an exact sighting",
         any("carried it" in x for x in guard.provenance_problems("eventListColumnL", ell)),
         guard.provenance_problems("eventListColumnL", ell))

    guard.OBS = _ledger({
        "2026-09-05-ko":       ("ko-KR", [_row("AXButton", help="입력 슬롯. 채널 스트립 입력 소스", description="입력 1"),
                                          _row("AXMenuBarItem", title="편집"),
                                          _row("AXMenuButton", title="편집", identifier="markerEdit:")]),
        "2026-09-05-ja":       ("ja-JP", [_row("AXButton", help="入力スロット")]),
        "2026-09-05-ko-blind": ("ko-KR", [_row("AXStaticText", value="something with_input and an L in it")]),
        "2026-09-05-en":       ("en-US", [_row("AXMenuItem", title="Export")]),
    })

    # 6. The MATCH MODE is data, not a guess from the label's name. An earlier cut inferred it from
    #    the name — `*Keyword` meant containment — and that was wrong in both directions against the
    #    real call sites. A block must declare it, and it must agree with how the product reads the
    #    set where the Swift can say.
    # The LABEL declares it, because coverage has no block to read one from and derived its own
    # when it was missing — so for the 9 sets the Swift cannot speak about, the two halves of this
    # guard checked the same claim under different rules.
    e = _entry(["입력 슬롯"], {"입력 슬롯": _prov()}, ko_measured, match=None)
    case("match mode is required on the label", any("declares no `match`" in x for x in pp(e)), pp(e))
    e = _entry(["입력 슬롯"], {"입력 슬롯": _prov(match="exact")}, ko_measured, match="contains")
    case("a block may not declare a mode the label contradicts",
         any("one label, one rule" in x for x in pp(e)), pp(e))

    # `trackSoloButton` IS read with containsAny at a call site, so the Swift can contradict the claim.
    # A set that is only passed to a helper (`outputSlotHelpKeyword`) cannot be derived, which is why
    # the block declares the mode rather than the guard inferring it everywhere.
    guard.OBS = _ledger({"2026-09-05-s": ("ko-KR", [_row("AXButton", help="솔로 설정")])})
    solo = _entry(["솔로"], {"솔로": _prov(record="2026-09-05-s", observed="솔로 설정",
                                          role="AXButton", attribute="help", match="exact")}, ko_measured,
                  canonical="Solo", declared=("AXButton",), match="exact")
    case("claiming exact for a containsAny set is refused",
         any("reads this set with `containsAny`" in x
             for x in guard.provenance_problems("trackSoloButton", solo)),
         guard.provenance_problems("trackSoloButton", solo))
    solo["match"] = "contains"
    solo["provenance"]["솔로"]["match"] = "contains"
    case("...and declaring it correctly is accepted",
         guard.provenance_problems("trackSoloButton", solo) == [],
         guard.provenance_problems("trackSoloButton", solo))

    # ...and an exact-matched set really is checked exactly: a menu title that merely CONTAINS the
    # variant is a different command, which is the attack this mode exists to stop.
    guard.OBS = _ledger({"2026-09-05-m": ("ko-KR", [_row("AXMenuItem", title="사이클 끔")])})
    off = _entry(["끔"], {"끔": _prov(record="2026-09-05-m", observed="사이클 끔",
                                     role="AXMenuItem", attribute="title", match="exact")}, ko_measured,
                 declared=("AXMenuItem",), match="exact")
    case("a longer menu title does not satisfy an exact match",
         any("carried it" in x for x in guard.provenance_problems("automationModeOff", off)),
         guard.provenance_problems("automationModeOff", off))
    guard.OBS = _ledger({
        "2026-09-05-ko":       ("ko-KR", [_row("AXButton", help="입력 슬롯. 채널 스트립 입력 소스", description="입력 1"),
                                          _row("AXMenuBarItem", title="편집"),
                                          _row("AXMenuButton", title="편집", identifier="markerEdit:")]),
        "2026-09-05-ja":       ("ja-JP", [_row("AXButton", help="入力スロット")]),
        "2026-09-05-ko-blind": ("ko-KR", [_row("AXStaticText", value="something with_input and an L in it")]),
        "2026-09-05-en":       ("en-US", [_row("AXMenuItem", title="Export")]),
    })

    # 7. A provenance block with no role or attribute is not a sighting at all.
    e = _entry(["입력 슬롯"], {"입력 슬롯": _prov(role=None, attribute=None)}, ko_measured)
    case("role and attribute are required", any("is not a sighting" in x for x in pp(e)), pp(e))

    # 7. The right string on the WRONG role is refused.
    e = _entry(["입력 슬롯"], {"입력 슬롯": _prov(role="AXMenuItem")}, ko_measured,
               declared=("AXButton", "AXMenuItem"))
    case("wrong role refused", any("no AXMenuItem whose help carried it" in x for x in pp(e)), pp(e))

    # 8. `observed` that does not contain the variant, and provenance for a non-variant.
    case("observed lacks variant", any("containing the variant" in x
         for x in pp(_entry(["입력 슬롯"], {"입력 슬롯": _prov(observed="else")}, ko_measured))), "")
    case("stray provenance", any("not one of its variants" in x
         for x in pp(_entry(["입력 슬롯"], {"출력 슬롯": _prov(observed="출력 슬롯")}, ko_measured))), "")

    # 9. THE SHARED-STRING ATTACK. `editMenuBar` and `markerListEditMenuButton` both say 편집. A
    #    record showing the MENU BAR must not back the toolbar BUTTON, and the role is what says so.
    bar = _entry([], None, ko_measured, cites={"ko-KR": "2026-09-05-ko"},
                 roles={"ko-KR": "AXMenuBarItem"}, canonical="편집", declared=("AXMenuBarItem",),
                 attrs={"ko-KR": "title"})
    case("menu-bar record backs the menu-bar label", cp(bar, "editMenuBar") == [], cp(bar, "editMenuBar"))
    btn = _entry([], None, ko_measured, cites={"ko-KR": "2026-09-05-ko"},
                 roles={"ko-KR": "AXToolbarButton"}, canonical="편집", declared=("AXToolbarButton",),
                 attrs={"ko-KR": "title"})
    case("...and not a role the record never showed",
         any("no AXToolbarButton whose title carried" in x for x in cp(btn, "markerListEditMenuButton")),
         cp(btn, "markerListEditMenuButton"))

    # 10. Coverage bookkeeping: a claim needs a record, the right locale, and a role.
    case("measured without record", any("claim of measurement" in x for x in cp(_entry([], None, ko_measured))), "")
    case("measured wrong locale", any("not ko-KR" in x for x in
         cp(_entry([], None, ko_measured, cites={"ko-KR": "2026-09-05-ja"}, roles={"ko-KR": "AXButton"},
                   attrs={"ko-KR": "help"}))), "")
    case("measured without a role", any("names no role" in x for x in
         cp(_entry([], None, ko_measured, cites={"ko-KR": "2026-09-05-ko"}))), "")
    case("unmeasured with provenance", any("it is measured" in x for x in
         cp(_entry(["입력 슬롯"], {"입력 슬롯": _prov()}, U))), "")

    # 11. `identifier` names the identifier and the record must have SEEN it on that role. The
    #     earlier version of this case asserted only that an arbitrary same-locale record was
    #     accepted, and called that "backed".
    ok = _entry([], None, dict(U, **{"ko-KR": "identifier"}), cites={"ko-KR": "2026-09-05-ko"},
                roles={"ko-KR": "AXMenuButton"}, idents={"ko-KR": "markerEdit:"},
                declared=("AXMenuButton",))
    case("identifier backed by a sighting of that identifier", cp(ok) == [], cp(ok))
    no_id = _entry([], None, dict(U, **{"ko-KR": "identifier"}), cites={"ko-KR": "2026-09-05-ko"},
                   roles={"ko-KR": "AXMenuButton"}, declared=("AXMenuButton",))
    case("identifier without the identifier", any("names no AXIdentifier" in x for x in cp(no_id)), cp(no_id))
    wrong_id = _entry([], None, dict(U, **{"ko-KR": "identifier"}), cites={"ko-KR": "2026-09-05-ko"},
                      roles={"ko-KR": "AXMenuButton"}, idents={"ko-KR": "notThis:"},
                      declared=("AXMenuButton",))
    case("identifier the record never saw", any("whose identifier is" in x for x in cp(wrong_id)), cp(wrong_id))

    # 12. An AXIdentifier is not a label. A canonical that happens to equal some element's
    #     identifier must not make the label `measured` — identifiers are not localised, and the
    #     claim is about what Logic SHOWS.
    guard.OBS = _ledger({"2026-09-05-id": ("ko-KR", [_row("AXButton", identifier="편집", help="unrelated")])})
    ident_only = _entry([], None, ko_measured, cites={"ko-KR": "2026-09-05-id"},
                        roles={"ko-KR": "AXButton"}, canonical="편집", declared=("AXButton",),
                        attrs={"ko-KR": "title"})
    case("an identifier is not a label sighting",
         any("carried any of this label" in x for x in cp(ident_only, "editMenuBar")),
         cp(ident_only, "editMenuBar"))
    guard.OBS = _ledger({
        "2026-09-05-ko":       ("ko-KR", [_row("AXButton", help="입력 슬롯. 채널 스트립 입력 소스", description="입력 1"),
                                          _row("AXMenuBarItem", title="편집"),
                                          _row("AXMenuButton", title="편집", identifier="markerEdit:")]),
        "2026-09-05-ja":       ("ja-JP", [_row("AXButton", help="入力スロット")]),
        "2026-09-05-ko-blind": ("ko-KR", [_row("AXStaticText", value="something with_input and an L in it")]),
        "2026-09-05-en":       ("en-US", [_row("AXMenuItem", title="Export")]),
    })

    # 13. Coverage that skips a locale, or uses a retired value.
    case("missing locale", any("expected exactly" in x for x in cp(_entry([], None, {"en-US": "unmeasured"}))), "")
    case("unknown coverage value refused",
         any("not one of" in x for x in cp(_entry([], None, dict(U, **{"ko-KR": "absent"})))), "")

    # 14. Evidence may not escape the evidence directory — a record could otherwise cite the very
    #     file whose claims it backs.
    #
    #     The earlier version of this case named `../locale/ui-labels.json`, which does not exist
    #     beside a temp ledger. `json.load` therefore failed and the sighting was refused for that
    #     reason — deleting the containment check entirely would not have failed the test. A control
    #     that cannot see the thing it controls for is not a control, so the escape target is now
    #     REAL and carries a row that would match if it were ever read.
    # `.resolve()` because macOS hands out `/var/folders/...`, which is itself a symlink to
    # `/private/var/...`. Left unresolved, a lexical containment check disagrees with a resolved one
    # about the ROOT, so it rejects legitimate evidence too — and the symlink case below then passes
    # under a broken implementation, for a reason that has nothing to do with symlinks.
    sandbox = Path(tempfile.mkdtemp()).resolve()
    (sandbox / "docs" / "observations" / "evidence").mkdir(parents=True)
    (sandbox / "elsewhere").mkdir()
    payload = json.dumps([_row("AXButton", help="입력 슬롯. 채널 스트립 입력 소스")], ensure_ascii=False)
    (sandbox / "elsewhere" / "planted.json").write_text(payload, encoding="utf-8")
    guard.OBS = str(sandbox / "docs" / "observations")

    # First prove the fixture is live: the same bytes UNDER evidence/ are read and do match.
    (sandbox / "docs" / "observations" / "evidence" / "real.json").write_text(payload, encoding="utf-8")
    inside = {"id": "i", "date": D, "host": {"locale": "ko-KR"}, "observations": [],
              "evidence": ["evidence/real.json"]}
    case("evidence under evidence/ IS read",
         guard.sighting(inside, "입력 슬롯", "AXButton", "help", "contains") is True,
         "the escape cases below would pass vacuously if this did not")

    outside = {"id": "x", "date": D, "host": {"locale": "ko-KR"}, "observations": [],
               "evidence": ["../../elsewhere/planted.json"]}
    case("evidence cannot escape by relative path",
         guard.sighting(outside, "입력 슬롯", "AXButton", "help", "contains") is False, "")

    # ...and not by a symlink either. `normpath` is lexical: `evidence/link.json` passed a
    # `startswith` test while resolving to the planted file, which is why this resolves realpath.
    try:
        (sandbox / "docs" / "observations" / "evidence" / "link.json").symlink_to(
            sandbox / "elsewhere" / "planted.json")
        linked = {"id": "s", "date": D, "host": {"locale": "ko-KR"}, "observations": [],
                  "evidence": ["evidence/link.json"]}
        case("evidence cannot escape by symlink",
             guard.sighting(linked, "입력 슬롯", "AXButton", "help", "contains") is False, "")
    except OSError:
        pass          # a filesystem without symlinks cannot host the attack either

    guard.OBS = _ledger({
        "2026-09-05-ko": ("ko-KR", [_row("AXButton", help="입력 슬롯. 채널 스트립 입력 소스"),
                                    _row("AXMenuBarItem", title="편집"),
                                    _row("AXMenuButton", title="편집", identifier="markerEdit:")]),
    })

    # 16. `observed` is a QUOTE of what the record carried, not a field the author fills in. A real
    #     record cited with invented extra text was accepted while only the variant was checked.
    ok_quote = _entry(["입력 슬롯"], {"입력 슬롯": _prov()}, ko_measured)
    case("an honest quote is accepted", pp(ok_quote) == [], pp(ok_quote))
    padded = _entry(["입력 슬롯"], {"입력 슬롯": _prov(observed="입력 슬롯. 채널 스트립 입력 소스 AND MORE")},
                    ko_measured)
    case("`observed` may not exceed what the record carried",
         any("actually carried" in x for x in pp(padded)), pp(padded))
    short = _entry(["입력 슬롯"], {"입력 슬롯": _prov(observed="입력 슬롯")}, ko_measured)
    case("...nor understate it", any("actually carried" in x for x in pp(short)), pp(short))
    # Compared RAW. Stripping both sides is not "character for character", and a padded quote
    # passed while the record held no such value — the documentation claimed the strict rule the
    # whole time this one was applied.
    padded = _entry(["입력 슬롯"],
                    {"입력 슬롯": _prov(observed="  입력 슬롯. 채널 스트립 입력 소스  ")}, ko_measured)
    case("...nor pad it with whitespace the record does not have",
         any("actually carried" in x for x in pp(padded)), pp(padded))

    # 17. The role must be one the LABEL declares. Without this, `editMenuBar` was backed by an
    #     AXMenuButton sighting belonging to a different label that shows the same string — the
    #     shared-string attack, arriving through provenance instead of through coverage.
    undeclared = _entry(["편집"], {"편집": _prov(role="AXMenuButton", attribute="title",
                                                observed="편집", match="exact")},
                        ko_measured, canonical="Edit", declared=("AXMenuBarItem",))
    case("provenance on an undeclared role is refused",
         any("not one of this label" in x for x in guard.provenance_problems("editMenuBar", undeclared)),
         guard.provenance_problems("editMenuBar", undeclared))
    nodecl = _entry(["편집"], {"편집": _prov(role="AXMenuBarItem", attribute="title",
                                            observed="편집", match="exact")},
                    ko_measured, canonical="Edit", declared=None)
    case("provenance with no declared roles at all is refused",
         any("declares no `roles`" in x for x in guard.provenance_problems("editMenuBar", nodecl)),
         guard.provenance_problems("editMenuBar", nodecl))

    # 18. A record's EXPECTATION is not a reading. These blocks are element-shaped on purpose, and
    #     that shape let a counterexample — "this is NOT what we see" — back a claim that we do.
    # A synthetic label keeps this provenance witness independent of product matching-mode changes.
    hyp = Path(tempfile.mkdtemp())
    (hyp / "h.json").write_text(json.dumps({
        "id": "h", "date": D, "host": {"locale": "ko-KR"},
        "observations": [{"what": "we predicted this and it was wrong",
                          "expected": _row("AXGroup", description="not 오토메이션 control")}]},
        ensure_ascii=False), encoding="utf-8")
    guard.OBS = str(hyp)
    fixture = _entry(["오토메이션"], {"오토메이션": _prov(record="h", role="AXGroup",
                                                       attribute="description", match="contains",
                                                       observed="not 오토메이션 control")},
                     ko_measured, declared=("AXGroup",))
    case("an `expected` block is not a sighting",
         any("carried it" in x for x in guard.provenance_problems("fixtureAutomationContext", fixture)),
         guard.provenance_problems("fixtureAutomationContext", fixture))
    # ...and the same bytes NOT under a hypothesis key are read, so the case above is not vacuous.
    (hyp / "h2.json").write_text(json.dumps({
        "id": "h2", "date": D, "host": {"locale": "ko-KR"},
        "observations": [{"what": "seen", "row": _row("AXGroup", description="not 오토메이션 control")}]},
        ensure_ascii=False), encoding="utf-8")
    seen = _entry(["오토메이션"], {"오토메이션": _prov(record="h2", role="AXGroup",
                                                    attribute="description", match="contains",
                                                    observed="not 오토메이션 control")},
                  ko_measured, declared=("AXGroup",))
    case("...but the same row outside one is",
         guard.provenance_problems("fixtureAutomationContext", seen) == [],
         guard.provenance_problems("fixtureAutomationContext", seen))

    # 18b. Coverage names the ATTRIBUTE it was read from, as provenance already does. Without it a
    #      string found in ANY attribute backed the claim, and some labels record in their own
    #      rationale which attribute is the readback and which is not.
    guard.OBS = _ledger({"2026-09-05-at": ("ko-KR", [_row("AXButton", help="입력 슬롯", title="전혀 다름")])})
    base_cov = dict(cites={"ko-KR": "2026-09-05-at"}, roles={"ko-KR": "AXButton"},
                    declared=("AXButton",), canonical="입력 슬롯")
    right = _entry([], None, ko_measured, attrs={"ko-KR": "help"}, **base_cov)
    case("coverage naming the attribute it was read from is accepted", cp(right) == [], cp(right))
    none_named = _entry([], None, ko_measured, **base_cov)
    case("coverage with no attribute is refused",
         any("no readable attribute" in x for x in cp(none_named)), cp(none_named))
    wrong = _entry([], None, ko_measured, attrs={"ko-KR": "title"}, **base_cov)
    case("coverage naming an attribute that did not carry it is refused",
         any("whose title carried" in x for x in cp(wrong)), cp(wrong))

    # 18c. MEASURED ABSENCE. "we looked and Logic shows none of these" was inexpressible: the ADR
    #      called it `measured`, and `measured` required a sighting CARRYING one of the strings —
    #      which a record proving absence can never produce. It collapsed into "nobody has looked".
    #     The claim also has to say WHICH element. `true` accepted any row of the declared role
    #     anywhere in the cited record, so an unrelated reading of some other button stood in for
    #     one nobody had looked at — the record was real, the role matched, and neither had
    #     anything to do with the label.
    P = "AXWindow/AXButton[target]"
    guard.OBS = _ledger({
        "2026-09-05-nil":  ("ko-KR", [_row("AXButton", help="전혀 다름", title="전혀 다름", path=P)]),
        "2026-09-05-gone": ("ko-KR", [_row("AXStaticText", value="전혀 다름", path=P)]),
        "2026-09-05-has":  ("ko-KR", [_row("AXButton", help="입력 슬롯", path=P)]),
        "2026-09-05-else": ("ko-KR", [_row("AXButton", help="전혀 다름", path="AXWindow/AXButton[other]")]),
    })
    absent = dict(roles={"ko-KR": "AXButton"}, declared=("AXButton",), canonical="입력 슬롯",
                  absent={"ko-KR": P})
    ok_absent = _entry([], None, ko_measured, cites={"ko-KR": "2026-09-05-nil"}, **absent)
    case("an element seen carrying none of the strings is measured absence",
         cp(ok_absent) == [], cp(ok_absent))
    never_found = _entry([], None, ko_measured, cites={"ko-KR": "2026-09-05-gone"}, **absent)
    case("absence about an element nobody located is refused",
         any("whose path carries" in x for x in cp(never_found)), cp(never_found))
    actually_there = _entry([], None, ko_measured, cites={"ko-KR": "2026-09-05-has"}, **absent)
    case("absence contradicted by the record is refused",
         any("that is a presence" in x for x in cp(actually_there)), cp(actually_there))
    substring = _entry([], None, ko_measured, cites={"ko-KR": "2026-09-05-nil"},
                       **dict(absent, absent={"ko-KR": "AX"}))
    case("a bare substring is not a locator",
         any("substring rather than a path" in x for x in cp(substring)), cp(substring))
    # ...and the comparison is the one a SIGHTING uses. These were two: `sighting` strips before an
    # exact test and the absence branch did not, so a padded value was a presence to one and an
    # absence to the other, about the same row.
    guard.OBS = _ledger({"2026-09-05-pad": ("ko-KR", [_row("AXButton", title="  입력 슬롯  ", path=P)])})
    # `match="exact"` on purpose: the two comparisons only ever disagreed on an exact test, because
    # containment gives the same answer whether or not the value was stripped.
    padded_row = _entry([], None, ko_measured, cites={"ko-KR": "2026-09-05-pad"},
                        **dict(absent, absent={"ko-KR": P}, match="exact"))
    case("a padded value is a presence to both halves, not an absence to one",
         any("that is a presence" in x for x in cp(padded_row)), cp(padded_row))
    guard.OBS = _ledger({
        "2026-09-05-nil":  ("ko-KR", [_row("AXButton", help="전혀 다름", title="전혀 다름", path=P)]),
        "2026-09-05-gone": ("ko-KR", [_row("AXStaticText", value="전혀 다름", path=P)]),
        "2026-09-05-has":  ("ko-KR", [_row("AXButton", help="입력 슬롯", path=P)]),
        "2026-09-05-else": ("ko-KR", [_row("AXButton", help="전혀 다름", path="AXWindow/AXButton[other]")]),
    })
    untargeted = _entry([], None, ko_measured, cites={"ko-KR": "2026-09-05-nil"},
                        **dict(absent, absent={"ko-KR": True}))
    case("absence that names no element is refused",
         any("must name the ELEMENT" in x for x in cp(untargeted)), cp(untargeted))
    wrong_element = _entry([], None, ko_measured, cites={"ko-KR": "2026-09-05-else"}, **absent)
    case("absence backed by a DIFFERENT element of the same role is refused",
         any("whose path carries" in x for x in cp(wrong_element)), cp(wrong_element))

    guard.OBS = _ledger({
        "2026-09-05-ko": ("ko-KR", [_row("AXButton", help="입력 슬롯. 채널 스트립 입력 소스")]),
    })

    # 19. `retired` excuses a label whose element Logic no longer shows, and it must say why —
    #     otherwise it is just `unmeasured` with the debt hidden.
    r_ok = _entry(["팬"], None, {loc: "retired" for loc in LOCALES},
                  retired={"reason": "superseded by sliderPanHint", "since": D})
    case("retired with a reason is accepted", cp(r_ok, "headerPanHint") == [], cp(r_ok, "headerPanHint"))
    # ...and a label the product STILL READS cannot be retired. Any nonempty reason used to skip
    # every other check, and since the projection then marks all three locales `retired` and the
    # ratchets count only literal `unmeasured`, a live label could be dropped from every ceiling by
    # asserting it was gone. `trackSoloButton` is still read by the product.
    # The audit reads Swift, so it must read it the way Swift is written: a use split across lines
    # was missed, and a label named only in a comment blocked an honest retirement.
    labels_mod = guard._module()
    import tempfile as _tf, os as _os
    src = Path(_tf.mkdtemp())
    (src / "Sources").mkdir()
    (src / "Sources" / "A.swift").write_text(
        "let a = AXLocalePolicy\n    .splitAcrossLines\n// AXLocalePolicy.onlyInAComment\n"
        "/* AXLocalePolicy.onlyInABlockComment */\n", encoding="utf-8")
    uses = labels_mod.swift_label_uses(str(src))
    case("a use split across lines counts", "splitAcrossLines" in uses, sorted(uses))
    case("a name in a line comment does not", "onlyInAComment" not in uses, sorted(uses))
    case("a name in a block comment does not", "onlyInABlockComment" not in uses, sorted(uses))

    live = sorted(guard._live_label_uses)[0] if guard._live_label_uses else None
    if live:
        r_live = _entry([], None, {loc: "retired" for loc in LOCALES},
                        retired={"reason": "claimed gone while the product still reads it"})
        case("a label the product still reads cannot be retired",
             any("still read in Sources/" in x for x in cp(r_live, live)), cp(r_live, live))
    r_bad = _entry(["팬"], None, {loc: "retired" for loc in LOCALES})
    case("retired without a reason is refused",
         any("names no `retired.reason`" in x for x in cp(r_bad, "headerPanHint")),
         cp(r_bad, "headerPanHint"))

    guard.OBS = _ledger({
        "2026-09-05-ko": ("ko-KR", [_row("AXButton", help="입력 슬롯. 채널 스트립 입력 소스")]),
        # Cited by the coverage cases below. The generator now refuses to carry a claim of
        # measurement whose record does not exist, so the record has to.
        "2026-09-05-en": ("en-US", [_row("AXMenuButton", title="Edit", identifier="markerEdit:")]),
    })

    # 15. Migration and carry-forward. The generator reads records from `labels.OBS_DIR`, so a fixture
    # ledger has to be pointed at there as well as at the guard.
    labels.OBS_DIR = guard.OBS
    v1 = {"schema": 1, "labels": {"inputSlotHelpKeyword": {"measured": {"입력 슬롯": _prov()}}}}
    built = labels.build(existing=v1)
    ent = built["labels"].get("inputSlotHelpKeyword") or {}
    case("measured block migrates", "입력 슬롯" in (ent.get("provenance") or {}), ent)
    case("measured derived", (ent.get("coverage") or {}).get("ko-KR") == "measured", ent.get("coverage"))
    case("schema is the current one", built.get("schema") == labels.SCHEMA == 3, built.get("schema"))
    v2 = {"schema": 2, "labels": {"inputSlotHelpKeyword": {
        "coverage": {"en-US": "measured", "ko-KR": "measured", "ja-JP": "unmeasured"},
        "coverage_records": {"en-US": "2026-09-05-en"}}}}
    cov = (labels.build(existing=v2)["labels"].get("inputSlotHelpKeyword") or {}).get("coverage") or {}
    case("cited measured survives", cov.get("en-US") == "measured", cov)
    # The claim of MEASUREMENT does not survive without its record -- that is the rule, and it
    # still holds. What the state falls BACK to changed: `inputSlotHelpKeyword` matches on
    # `입력 슬롯`, a string Apple ships in Korean, so the honest answer is `derived` rather than
    # `unmeasured`. Calling it unmeasured would say nobody knows, and the corpus knows.
    case("uncited measured is not still measured", cov.get("ko-KR") != "measured", cov)
    case("uncited measured falls back to what the corpus supports",
         cov.get("ko-KR") in ("derived", "unmeasured"), cov)
    case("and a locale Apple does not ship it in stays unmeasured",
         cov.get("ja-JP") in ("derived", "unmeasured"), cov)

    # All three citation maps must travel together. Carrying only the record id meant the next
    # `--write` stripped the role and the identifier, and the guard then rejected a claim that had
    # been valid — regeneration turning evidence into a failure.
    v3 = {"schema": 2, "labels": {"inputSlotHelpKeyword": {
        "coverage": {"en-US": "identifier", "ko-KR": "unmeasured", "ja-JP": "unmeasured"},
        "coverage_records": {"en-US": "2026-09-05-en"},
        "coverage_roles": {"en-US": "AXMenuButton"},
        "coverage_identifiers": {"en-US": "markerEdit:"}}}}
    built3 = labels.build(existing=v3)["labels"].get("inputSlotHelpKeyword") or {}
    case("role survives regeneration", (built3.get("coverage_roles") or {}).get("en-US") == "AXMenuButton", built3)
    case("identifier survives regeneration",
         (built3.get("coverage_identifiers") or {}).get("en-US") == "markerEdit:", built3)

    # `evidence_scope` has to survive a `--write` more than the other carried fields do: it is how
    # a RETRACTION is written down, and a retraction a regeneration erases is one the next campaign
    # run silently undoes — which is the failure it was added for (#793).
    scope = {"path_contains": "AXWindow[", "reason": "the Marker List is a window"}
    v4 = {"schema": 2, "labels": {"inputSlotHelpKeyword": {"evidence_scope": scope}}}
    built4 = labels.build(existing=v4)["labels"].get("inputSlotHelpKeyword") or {}
    case("evidence_scope survives regeneration", built4.get("evidence_scope") == scope, built4)

    # The product folds case in every mode (`caseInsensitiveCompare`, and `.caseInsensitive` on
    # `containsAny`), so the guard does too. Measured 2026-09-05: Logic shows the arrange canvas as
    # `Tracks contents` and `trackContentExplicit` stores `tracks contents`, because the classifier
    # lowercases before the lookup. Held case-sensitively this reading was unrecordable, and the
    # only way to satisfy the guard was to write a variant Logic does not show.
    #
    # The third case is the one that keeps the fold from being a hole: if absence were still judged
    # case-sensitively, changing the case of a string Logic really shows would turn a presence into
    # a claim that nobody shows it.
    guard.OBS = _ledger({"2026-09-05-case": ("en-US", [
        _row("AXGroup", description="Tracks contents",
             path="AXWindow[x]/AXScrollArea/AXGroup[Tracks contents]")])})
    en_measured = dict(U, **{"en-US": "measured"})
    folded = _entry(["tracks contents"], None, en_measured, canonical="트랙 콘텐츠", match="exact",
                    declared=("AXGroup",), cites={"en-US": "2026-09-05-case"},
                    roles={"en-US": "AXGroup"}, attrs={"en-US": "description"})
    case("case-differing reading is a sighting", cp(folded) == [], cp(folded))

    other = _entry(["track contents"], None, en_measured, canonical="트랙 콘텐츠", match="exact",
                   declared=("AXGroup",), cites={"en-US": "2026-09-05-case"},
                   roles={"en-US": "AXGroup"}, attrs={"en-US": "description"})
    case("a different string is still not a sighting",
         any("carried any of this label's strings" in x for x in cp(other)), cp(other))

    absent = _entry(["tracks contents"], None, en_measured, canonical="트랙 콘텐츠", match="exact",
                    declared=("AXGroup",), cites={"en-US": "2026-09-05-case"},
                    roles={"en-US": "AXGroup"}, absent={"en-US": "AXScrollArea/AXGroup["})
    case("case-differing presence defeats an absence claim",
         any("that is a presence" in x for x in cp(absent)), cp(absent))

    quoted = _entry(["tracks contents"], {"tracks contents": _prov(
        record="2026-09-05-case", locale="en-US", observed="Tracks contents", role="AXGroup",
        attribute="description", match="exact")}, en_measured, canonical="트랙 콘텐츠", match="exact",
        declared=("AXGroup",))
    case("a verbatim quote of a case-differing value is provenance",
         guard.provenance_problems("trackContentExplicit", quoted) == [],
         guard.provenance_problems("trackContentExplicit", quoted))

    lowered = _entry(["tracks contents"], {"tracks contents": _prov(
        record="2026-09-05-case", locale="en-US", observed="tracks contents", role="AXGroup",
        attribute="description", match="exact")}, en_measured, canonical="트랙 콘텐츠", match="exact",
        declared=("AXGroup",))
    case("the quote itself is still held raw",
         any("quotes observed" in x for x in guard.provenance_problems("trackContentExplicit", lowered)),
         guard.provenance_problems("trackContentExplicit", lowered))

    # `.exactStrict` is not a stricter `.exact`; it is a different comparison. Both fold case and
    # only `exact` trims the OBSERVED value, so a ledger holding one `exact` certifies a padded
    # reading the product refuses. Found by review 2026-09-05 with this exact shape: an AXGroup
    # whose description reads `" 再生ヘッドの位置 "`, cited for a label the product reads with
    # `.exactStrict`.
    guard.OBS = _ledger({"2026-09-05-pad": ("ja-JP", [
        _row("AXGroup", description=" 再生ヘッドの位置 ",
             path="AXWindow[x]/AXGroup[コントロールバー]/AXGroup[再生ヘッドの位置]")])})
    ja_measured = dict(U, **{"ja-JP": "measured"})

    def padded(match):
        return _entry(["再生ヘッドの位置"], None, ja_measured, canonical="playhead position",
                      match=match, declared=("AXGroup",), cites={"ja-JP": "2026-09-05-pad"},
                      roles={"ja-JP": "AXGroup"}, attrs={"ja-JP": "description"})

    case("a padded reading satisfies exact, which trims",
         cp(padded("exact"), "someTrimmingLabel") == [], cp(padded("exact"), "someTrimmingLabel"))
    case("a padded reading does NOT satisfy exact_strict, which does not",
         any("carried any of this label's strings" in x
             for x in cp(padded("exact_strict"), "someStrictLabel")),
         cp(padded("exact_strict"), "someStrictLabel"))

    # And the mode is not the author's to pick where the Swift can say. The label below is one the
    # product really does read with `.exactStrict`, so declaring anything else is refused.
    strict_name = sorted(guard._exact_strict)[0] if guard._exact_strict else None
    if strict_name:
        mislabelled = _entry(["x"], None, U, canonical="x", match="exact", declared=("AXGroup",))
        case("a set the Swift reads strictly may not declare a looser mode",
             any("`.exactStrict`" in x for x in guard.label_match(strict_name, mislabelled)[1]),
             guard.label_match(strict_name, mislabelled)[1])

    # The FOURTH mode. `.prefix` anchors, so containment — which the ledger used for the one label
    # read this way — accepts a sighting in the middle of a value that the product refuses. Found
    # while fixing the `.exactStrict` gap; same shape, opposite end of the same spectrum.
    guard.OBS = _ledger({"2026-09-05-pre": ("ko-KR", [
        _row("AXMenuItem", title="실행 취소 가져오기",
             path="AXMenuBar/AXMenuBarItem[편집]/AXMenu/AXMenuItem[실행 취소 가져오기]"),
        _row("AXMenuItem", title="마지막 실행 취소",
             path="AXMenuBar/AXMenuBarItem[편집]/AXMenu/AXMenuItem[마지막 실행 취소]")])})
    ko_pre = dict(U, **{"ko-KR": "measured"})

    def anchored(match, variant):
        return _entry([variant], None, ko_pre, canonical="Undo", match=match,
                      declared=("AXMenuItem",), cites={"ko-KR": "2026-09-05-pre"},
                      roles={"ko-KR": "AXMenuItem"}, attrs={"ko-KR": "title"})

    case("prefix accepts a value that STARTS with the label",
         cp(anchored("prefix", "실행 취소"), "anchoredHit") == [],
         cp(anchored("prefix", "실행 취소"), "anchoredHit"))
    # `취소` occurs inside both rows and starts neither — the one shape the two modes disagree
    # about. An earlier draft used `마지막 실행`, which IS a prefix of the second row, so it asserted
    # nothing and passed under both.
    case("prefix REFUSES a value that merely contains it",
         any("carried any of this label's strings" in x
             for x in cp(anchored("prefix", "취소"), "midValue")),
         cp(anchored("prefix", "취소"), "midValue"))
    case("contains would have accepted that same mid-value sighting",
         cp(anchored("contains", "취소"), "midValueLoose") == [],
         cp(anchored("contains", "취소"), "midValueLoose"))

    prefix_name = sorted(guard._prefix)[0] if guard._prefix else None
    if prefix_name:
        loose = _entry(["x"], None, U, canonical="x", match="contains", declared=("AXMenuItem",))
        case("a set the Swift reads with .prefix may not declare containment",
             any("`.prefix`" in x for x in guard.label_match(prefix_name, loose)[1]),
             guard.label_match(prefix_name, loose)[1])

    # WHERE, and why `roles` cannot answer it. Measured 2026-09-05: four labels had a sighting
    # satisfying every rule this guard had — string, role, attribute, locale, real record — and all
    # four were the WRONG ELEMENT. `markerListEditMenuButton` means the Marker List toolbar's Edit
    # button; the sightings were AXMenuButtons labelled `編集` in the arrange window and in the
    # mixer. Logic puts the same role in many containers, and the role distinguishes kinds.
    #
    # The record already carried the answer — every census row has a `path` — and provenance had no
    # field that read it.
    guard.OBS = _ledger({"2026-09-05-where": ("ja-JP", [
        _row("AXMenuButton", description="編集",
             path="AXWindow[x]/AXGroup[トラック]/AXGroup/AXMenuButton[編集]"),
        _row("AXMenuButton", description="編集",
             path="AXWindow[x]/AXGroup[ミキサー]/AXGroup/AXMenuButton[編集]")])})
    ja_where = dict(U, **{"ja-JP": "measured"})

    def sited(path_contains):
        block_ = _prov(record="2026-09-05-where", locale="ja-JP", observed="編集",
                       role="AXMenuButton", attribute="description", match="exact")
        if path_contains is not None:
            block_["path_contains"] = path_contains
        return _entry(["編集"], {"編集": block_}, ja_where, canonical="Edit", match="exact",
                      declared=("AXMenuButton",))

    case("without a path, the arrange window's button backs the Marker List's label",
         guard.provenance_problems("markerListEditMenuButton", sited(None)) == [],
         guard.provenance_problems("markerListEditMenuButton", sited(None)))
    case("with the Marker List named, the same record no longer backs it",
         any("no AXMenuButton whose description carried it at a path containing" in x
             for x in guard.provenance_problems("markerListEditMenuButton",
                                                sited("AXWindow[Marker List]"))),
         guard.provenance_problems("markerListEditMenuButton", sited("AXWindow[Marker List]")))
    case("a path the sighting IS at still backs it",
         guard.provenance_problems("someArrangeLabel", sited("AXGroup[トラック]")) == [],
         guard.provenance_problems("someArrangeLabel", sited("AXGroup[トラック]")))

    # CANONICAL EQUIVALENCE, which Swift has and Python does not. `String.range(of:options:)`
    # without `.literal` and `caseInsensitiveCompare` both treat NFC and NFD forms of the same text
    # as equal; `==`, `in` and `startswith` are code-point comparisons. A record carrying decomposed
    # Hangul — which is what a good deal of macOS text is — was refused for a label the product
    # matches. Raised by review, 2026-09-05.
    import unicodedata as _ud
    _nfd = _ud.normalize("NFD", "입력 슬롯")
    case("a decomposed value matches a composed label, exactly",
         guard.carries(_nfd, "입력 슬롯", "exact"), repr(_nfd))
    case("...and by prefix",
         guard.carries(_ud.normalize("NFD", "입력 슬롯 어쩌고"), "입력 슬롯", "prefix"), "")
    case("...and by containment",
         guard.carries(_ud.normalize("NFD", "어쩌고 입력 슬롯 저쩌고"), "입력 슬롯", "contains"), "")
    case("a composed value matches a decomposed label too",
         guard.carries("입력 슬롯", _nfd, "exact"), "")
    case("normalising does not make unrelated text match",
         not guard.carries(_ud.normalize("NFD", "출력 슬롯"), "입력 슬롯", "exact"), "")

    # The COVERAGE half of `path_contains`. Two of the three false claims this branch retracts
    # were coverage, not provenance — so a where-constraint on provenance alone would have left the
    # same mistake available in the other half of the same file.
    guard.OBS = _ledger({"2026-09-05-cov": ("en-US", [
        _row("AXMenuItem", title="Delete",
             path="AXMenuBar/AXMenuBarItem[Edit]/AXMenu/AXMenuItem[Delete]")])})
    en_cov = dict(U, **{"en-US": "measured"})

    def covered(path):
        e = _entry(["삭제"], None, en_cov, canonical="Delete", match="exact",
                   declared=("AXMenuItem",), cites={"en-US": "2026-09-05-cov"},
                   roles={"en-US": "AXMenuItem"}, attrs={"en-US": "title"})
        if path is not None:
            e["coverage_paths"] = {"en-US": path}
        return e

    case("without a path, the application's Edit menu backs the Marker List's label",
         cp(covered(None), "markerListDeleteMenuItem") == [], cp(covered(None), "markerListDeleteMenuItem"))
    case("with the Marker List named, the same record no longer backs it",
         any("at a path containing" in x
             for x in cp(covered("AXWindow[Marker List]"), "markerListDeleteMenuItem")),
         cp(covered("AXWindow[Marker List]"), "markerListDeleteMenuItem"))

    # 16. `evidence_scope`: a label declares WHERE its evidence may come from, and both halves of
    #     this guard read it. The two cases are the ones measured on 2026-09-06 (#793): a claim
    #     retracted because the census that backed it walked the application menu bar, where the
    #     same role carries the same string, and which the proposer then re-added verbatim because
    #     the retraction lived nowhere a tool could read.
    guard.OBS = _ledger({
        "2026-09-06-menus":  ("en-US", [_row("AXMenuItem", title="Delete",
                                             path="AXMenuBar/AXMenuBarItem[Edit]/AXMenu/AXMenuItem[Delete]")],
                              "arrange.menus"),
        "2026-09-06-window": ("en-US", [_row("AXMenuItem", title="Delete",
                                             path="AXWindow[Marker List]/AXMenuItem[Delete]")],
                              "arrange.window"),
    })
    en_m = dict(U, **{"en-US": "measured"})

    def scoped(record, scope=None, path=None, coverage=True):
        e = _entry(["Delete"] if not coverage else [], None,
                   en_m if coverage else U, canonical="Delete", match="exact",
                   declared=("AXMenuItem",))
        if coverage:
            e["coverage_records"] = {"en-US": record}
            e["coverage_roles"] = {"en-US": "AXMenuItem"}
            e["coverage_attributes"] = {"en-US": "title"}
        else:
            e["variants"] = ["Delete"]
            e["canonical"] = "unrelated canonical"
            e["provenance"] = {"Delete": _prov(record=record, locale="en-US", observed="Delete",
                                               role="AXMenuItem", attribute="title", match="exact")}
            if path:
                e["provenance"]["Delete"]["path_contains"] = path
        if scope is not None:
            e["evidence_scope"] = scope
        return e

    WINDOW = {"path_contains": "AXWindow[", "reason": "the Marker List is a window"}
    PLUGIN = {"surfaces": ["plugin.window"], "reason": "the plug-in window's own View menu"}

    # 16a. The defect, reproduced: with no scope the menu-bar reading backs the label, on both halves.
    case("unscoped, a menu-bar reading backs a Marker List label (provenance)",
         pp(scoped("2026-09-06-menus", coverage=False)) == [],
         pp(scoped("2026-09-06-menus", coverage=False)))
    case("unscoped, a menu-bar reading backs a Marker List label (coverage)",
         cp(scoped("2026-09-06-menus")) == [], cp(scoped("2026-09-06-menus")))

    # 16b. Scoped by path, the same record no longer backs it — and the message says where.
    case("a label-level path refuses the menu-bar provenance",
         any("at a path containing" in x and "AXWindow[" in x
             for x in pp(scoped("2026-09-06-menus", WINDOW, coverage=False))),
         pp(scoped("2026-09-06-menus", WINDOW, coverage=False)))
    case("a label-level path refuses the menu-bar coverage",
         any("at a path containing" in x and "AXWindow[" in x
             for x in cp(scoped("2026-09-06-menus", WINDOW))),
         cp(scoped("2026-09-06-menus", WINDOW)))

    # 16c. …and the scope is a constraint, not a ban: the right window still backs it.
    case("the same scope admits the reading taken in the window",
         pp(scoped("2026-09-06-window", WINDOW, coverage=False)) == []
         and cp(scoped("2026-09-06-window", WINDOW)) == [],
         pp(scoped("2026-09-06-window", WINDOW, coverage=False))
         + cp(scoped("2026-09-06-window", WINDOW)))

    # 16d. Surfaces are checked before anything about the element, and named when they refuse.
    case("a surface outside the scope is refused, by name (provenance)",
         any("evidence_scope.surfaces" in x and "arrange.menus" in x
             for x in pp(scoped("2026-09-06-menus", PLUGIN, coverage=False))),
         pp(scoped("2026-09-06-menus", PLUGIN, coverage=False)))
    case("a surface outside the scope is refused, by name (coverage)",
         any("evidence_scope.surfaces" in x and "arrange.menus" in x
             for x in cp(scoped("2026-09-06-menus", PLUGIN))),
         cp(scoped("2026-09-06-menus", PLUGIN)))

    # 16e. A block carrying its OWN fragment does not escape its label's — both are requirements.
    #      Without the AND this is exactly how the hole reappears one level down.
    #      Each direction is checked on a record that SATISFIES the other fragment, so a case
    #      cannot pass because the fragment it is not about did the refusing.
    label_fails = scoped("2026-09-06-menus", WINDOW, path="AXMenuBar/", coverage=False)
    case("the block's fragment is satisfied and the LABEL's is not — still refused",
         any("at a path containing" in x for x in pp(label_fails)), pp(label_fails))
    block_fails = scoped("2026-09-06-window", WINDOW, path="AXMenuBar/", coverage=False)
    case("the label's fragment is satisfied and the BLOCK's is not — still refused",
         any("at a path containing" in x for x in pp(block_fails)), pp(block_fails))

    # 16f. The declaration itself has to be one that can refuse something.
    def sp(scope):
        return guard.scope_problems("x", {"evidence_scope": scope}, {"plugin.window"})

    case("a scope with no reason is refused",
         any("`reason`" in x for x in sp({"path_contains": "AXWindow["})), sp({"path_contains": "AXWindow["}))
    case("a scope that constrains nothing is refused",
         any("constrains nothing" in x for x in sp({"reason": "because"})), sp({"reason": "because"}))
    case("an unknown key is refused",
         any("unknown key" in x for x in sp({"reason": "r", "surfaces": ["plugin.window"], "nope": 1})),
         sp({"reason": "r", "surfaces": ["plugin.window"], "nope": 1}))
    case("a surface absent from SURFACES.md is refused",
         any("SURFACES.md" in x for x in sp({"reason": "r", "surfaces": ["arrange.nowhere"]})),
         sp({"reason": "r", "surfaces": ["arrange.nowhere"]}))
    case("an empty surfaces list is refused",
         any("non-empty list" in x for x in sp({"reason": "r", "surfaces": []})),
         sp({"reason": "r", "surfaces": []}))
    case("a blank path_contains is refused",
         any("constrains nothing" in x for x in sp({"reason": "r", "path_contains": "  "})),
         sp({"reason": "r", "path_contains": "  "}))
    # A malformed fragment must be NAMED, not dropped. Generalising the single fragment into a
    # tuple made `5` and `["a", 2]` filter to nothing and impose no constraint, where before they
    # raised on the `in` comparison — a loud failure turned into a false green. The same predicate
    # answers for all three sites, so they cannot disagree about what a usable fragment is.
    for bad in (5, ["a", 2], [], {"a": 1}):
        case(f"a path_contains of {bad!r} is refused rather than ignored",
             any("imposes no constraint" in x for x in sp({"reason": "r", "path_contains": bad})),
             sp({"reason": "r", "path_contains": bad}))
    case("a list of fragments is accepted",
         sp({"reason": "r", "path_contains": ["AXWindow[", "AXMenuItem"]}) == [],
         sp({"reason": "r", "path_contains": ["AXWindow[", "AXMenuItem"]}))
    malformed = scoped("2026-09-06-window", WINDOW, coverage=False)
    malformed["provenance"]["Delete"]["path_contains"] = 5
    case("a malformed path_contains on a BLOCK is named too",
         any("imposes no constraint" in x for x in pp(malformed)), pp(malformed))
    mal_cov = scoped("2026-09-06-window", WINDOW)
    mal_cov["coverage_paths"] = {"en-US": 5}
    case("a malformed coverage_paths entry is named too",
         any("imposes no constraint" in x for x in cp(mal_cov)), cp(mal_cov))
    case("a scope that is not an object is refused",
         any("must be an object" in x for x in sp(["AXWindow["])), sp(["AXWindow["]))
    case("a well-formed scope is accepted",
         sp({"reason": "r", "surfaces": ["plugin.window"], "path_contains": "AXWindow["}) == [],
         sp({"reason": "r", "surfaces": ["plugin.window"], "path_contains": "AXWindow["}))
    case("a label with no scope is asked nothing",
         guard.scope_problems("x", {}, {"plugin.window"}) == [], "")
    # 16g. THE SIX FINDINGS of the 2026-09-07 review, each reproduced through the guard's real
    #      entry points rather than by calling a helper. Five of the six were only reachable there,
    #      and the sixth — the list of fragments — was a case that passed by asking `scope_problems`
    #      whether a list is well formed while nothing checked that the list is ENFORCED.
    #
    #      A record whose header names one surface, carrying an evidence file with rows from
    #      another. `_rows` walks both, so checking the header alone let a surface scope be
    #      laundered: a real en-US track-header record handed back the application menu's Delete.
    #      Both records below are HEADED `arrange.track_headers`, so the record-level check admits
    #      them and cannot be what refuses either. The difference is only in the rows their shared
    #      evidence file carries — which is the whole attack.
    ev = Path(tempfile.mkdtemp())
    (ev / "evidence").mkdir()
    (ev / "evidence" / "honest.json").write_text(json.dumps([
        _row("AXMenuItem", title="Delete", surface="arrange.track_headers",
             path="AXWindow[x]/AXOutline/AXRow/AXMenuItem[Delete]"),
    ]), encoding="utf-8")
    (ev / "evidence" / "laundered.json").write_text(json.dumps([
        _row("AXMenuItem", title="Delete", surface="arrange.menus",
             path="AXMenuBar/AXMenuBarItem[Edit]/AXMenu/AXMenuItem[Delete]"),
    ]), encoding="utf-8")
    for stem, eviname in (("honest", "honest.json"), ("laundered", "laundered.json")):
        (ev / f"2026-09-07-{stem}.json").write_text(json.dumps({
            "id": f"2026-09-07-{stem}", "date": D, "host": {"locale": "en-US"},
            "surface": "arrange.track_headers", "observations": [],
            "evidence": [f"evidence/{eviname}"]}), encoding="utf-8")
    guard.OBS = str(ev)

    def laundered(record, scope):
        e = _entry([], None, dict(U, **{"en-US": "measured"}), canonical="Delete", match="exact",
                   declared=("AXMenuItem",))
        e["coverage_records"] = {"en-US": record}
        e["coverage_roles"] = {"en-US": "AXMenuItem"}
        e["coverage_attributes"] = {"en-US": "title"}
        e["evidence_scope"] = scope
        return e

    HEADERS = {"surfaces": ["arrange.track_headers"], "reason": "the track rail"}
    case("a scoped record whose row is really from that surface backs the claim",
         cp(laundered("2026-09-07-honest", HEADERS)) == [],
         cp(laundered("2026-09-07-honest", HEADERS)))
    # Same header, same scope, same role, same string. The ONLY difference is that the row inside
    # the evidence file belongs to another surface — so if this passes, the scope means nothing
    # wherever an evidence file is shared.
    case("a row laundered in through a shared evidence file does not back it",
         any("has no AXMenuItem" in x for x in cp(laundered("2026-09-07-laundered", HEADERS))),
         cp(laundered("2026-09-07-laundered", HEADERS)))
    # And the record-level check is still there, refusing before the rows are read at all.
    MIXER = {"surfaces": ["mixer.inserts"], "reason": "an insert slot"}
    case("a record whose own surface is outside the scope is refused by name",
         any("evidence_scope.surfaces" in x
             for x in cp(laundered("2026-09-07-honest", MIXER))),
         cp(laundered("2026-09-07-honest", MIXER)))

    #      Measured ABSENCE and `identifier` coverage select rows themselves instead of calling
    #      `sighting`, so a scope added only at the `sighting` call sites left both exempt.
    (ev / "2026-09-07-menus.json").write_text(json.dumps({
        "id": "2026-09-07-menus", "date": D, "host": {"locale": "en-US"},
        "surface": "arrange.menus",
        "observations": [{"rows": [
            _row("AXMenuItem", title="Paste", identifier="delete:",
                 path="AXMenuBar/AXMenuBarItem[Edit]/AXMenu/AXMenuItem[Paste]")]}]},
        ), encoding="utf-8")
    WINDOW_ONLY = {"path_contains": "AXWindow[", "reason": "the Marker List is a window"}

    def out_of_scope(state, extra):
        e = _entry([], None, dict(U, **{"en-US": state}), canonical="Delete", match="exact",
                   declared=("AXMenuItem",))
        e["coverage_records"] = {"en-US": "2026-09-07-menus"}
        e["coverage_roles"] = {"en-US": "AXMenuItem"}
        e["coverage_attributes"] = {"en-US": "title"}
        e["evidence_scope"] = WINDOW_ONLY
        e.update(extra)
        return e

    absent = out_of_scope("measured", {"coverage_absent": {"en-US": "AXMenu/AXMenuItem[Paste]"}})
    case("measured ABSENCE is held to the label's scope",
         any("evidence_scope" in x for x in cp(absent)), cp(absent))
    ident = out_of_scope("identifier", {"coverage_identifiers": {"en-US": "delete:"}})
    case("`identifier` coverage is held to the label's scope",
         any("evidence_scope" in x for x in cp(ident)), cp(ident))

    for base, name in ((absent, "measured absence"), (ident, "identifier")):
        constrained = dict(base, coverage_paths={"en-US": "AXWindow[Marker List]"})
        constrained.pop("evidence_scope")
        case(f"{name} must satisfy this locale's own coverage path", bool(cp(constrained)), cp(constrained))
        constrained["coverage_paths"] = {"en-US": ["AXMenuBarItem[Edit]", "AXMenuItem[Paste]"]}
        case(f"{name} accepts the same row on its recorded path", not cp(constrained), cp(constrained))
        constrained["coverage_paths"]["en-US"].append("AXWindow[Marker List]")
        case(f"{name} needs every fragment on one row", bool(cp(constrained)), cp(constrained))

    #      An explicit `null` is not an absent key: it reads as a declared constraint and is one
    #      until it is read, when it becomes nothing.
    case("a path_contains written as null is refused, not treated as absent",
         any("imposes no constraint" in x for x in sp({"reason": "r", "surfaces": ["plugin.window"],
                                                       "path_contains": None})),
         sp({"reason": "r", "surfaces": ["plugin.window"], "path_contains": None}))
    guard.OBS = _ledger({
        "2026-09-06-window": ("en-US", [_row("AXMenuItem", title="Delete",
                                             path="AXWindow[Marker List]/AXMenuItem[Delete]")],
                              "arrange.window"),
    })
    nulled = scoped("2026-09-06-window", WINDOW, coverage=False)
    nulled["provenance"]["Delete"]["path_contains"] = None
    case("a block's path_contains written as null is refused too",
         any("imposes no constraint" in x for x in pp(nulled)), pp(nulled))

    #      And the list of fragments has to be ENFORCED, not merely accepted as well formed.
    listed = scoped("2026-09-06-window", {"path_contains": ["AXWindow[", "AXOutline"],
                                          "reason": "both"}, coverage=False)
    case("every fragment in a list is required, not just the first",
         any("at a path containing" in x for x in pp(listed)), pp(listed))
    both_ok = scoped("2026-09-06-window", {"path_contains": ["AXWindow[", "AXMenuItem"],
                                           "reason": "both"}, coverage=False)
    case("a list whose fragments are all present is admitted",
         pp(both_ok) == [], pp(both_ok))

    # 16h. THE SECOND REVIEW, of the fixes above. Narrowing which rows a branch looks at is
    #      conservative for a claim of PRESENCE and the exact opposite for a claim of ABSENCE:
    #      every row the scope drops is a presence that stops contradicting it. The fixture is the
    #      one that review built — an UNTAGGED inline row carrying the string, a tagged row carrying
    #      something else, and a scope that admits only the tagged one.
    ab = Path(tempfile.mkdtemp())
    (ab / "2026-09-07-mixed.json").write_text(json.dumps({
        "id": "2026-09-07-mixed", "date": D, "host": {"locale": "en-US"},
        "surface": "arrange.track_headers",
        "observations": [{"rows": [
            _row("AXMenuItem", title="Delete", path="AXWindow[x]/AXOutline/AXMenuItem[Delete]"),
            _row("AXMenuItem", title="Paste", surface="arrange.track_headers",
                 path="AXWindow[x]/AXOutline/AXMenuItem[Paste]")]}]}), encoding="utf-8")
    guard.OBS = str(ab)

    def false_absence(scope):
        e = _entry([], None, dict(U, **{"en-US": "measured"}), canonical="Delete", match="exact",
                   declared=("AXMenuItem",))
        e["coverage_records"] = {"en-US": "2026-09-07-mixed"}
        e["coverage_roles"] = {"en-US": "AXMenuItem"}
        e["coverage_attributes"] = {"en-US": "title"}
        e["coverage_absent"] = {"en-US": "AXWindow[x]/AXOutline"}
        if scope:
            e["evidence_scope"] = scope
        return e

    HEADERS = {"surfaces": ["arrange.track_headers"], "reason": "the track rail"}
    case("a scope cannot hide the presence that contradicts an absence claim",
         any("that is a presence" in x for x in cp(false_absence(HEADERS))),
         cp(false_absence(HEADERS)))
    case("...and the same claim is refused without a scope too, for the same reason",
         any("that is a presence" in x for x in cp(false_absence(None))),
         cp(false_absence(None)))

    #      The over-correction, found by round three: a row EXPLICITLY tagged with another surface
    #      is not evidence against an absence claim about this one. Both rows share a path and a
    #      role, so no narrower `coverage_absent` can separate them — only `surface` does, and
    #      refusing on it made an honest claim inexpressible. Untagged rows still count (above);
    #      demonstrably-elsewhere rows do not.
    (ab / "2026-09-07-tagged.json").write_text(json.dumps({
        "id": "2026-09-07-tagged", "date": D, "host": {"locale": "en-US"},
        "surface": "arrange.track_headers",
        "observations": [{"rows": [
            _row("AXMenuItem", title="Paste", surface="arrange.track_headers",
                 path="AXWindow[x]/AXOutline/AXMenuItem[Paste]"),
            _row("AXMenuItem", title="Delete", surface="arrange.menus",
                 path="AXWindow[x]/AXOutline/AXMenuItem[Delete]")]}]}), encoding="utf-8")

    def honest_absence():
        e = false_absence(HEADERS)
        e["coverage_records"] = {"en-US": "2026-09-07-tagged"}
        return e

    case("a row tagged with another surface does not contradict this scope's absence",
         cp(honest_absence()) == [], cp(honest_absence()))

    #      Round four: the `coverage_absent` locator filters on `path`, so a row that cannot say
    #      where it is disappeared BEFORE the tri-state could classify it — and an untagged,
    #      pathless row carrying the string is exactly the presence round two established must
    #      count. Unlocatable is `unknown`, and unknown counts against an absence.
    (ab / "2026-09-07-pathless.json").write_text(json.dumps({
        "id": "2026-09-07-pathless", "date": D, "host": {"locale": "en-US"},
        "surface": "arrange.track_headers",
        "observations": [{"rows": [
            {"role": "AXMenuItem", "title": "Delete"},
            _row("AXMenuItem", title="Paste", surface="arrange.track_headers",
                 path="AXWindow[x]/AXOutline/AXMenuItem[Paste]")]}]}), encoding="utf-8")

    def pathless_absence():
        e = false_absence(HEADERS)
        e["coverage_records"] = {"en-US": "2026-09-07-pathless"}
        return e

    case("a pathless row carrying the string still contradicts an absence claim",
         any("that is a presence" in x for x in cp(pathless_absence())), cp(pathless_absence()))

    #      ...and a path that is not a string is not a path. `str(["AXWindow["])` contains the
    #      fragment, so a list satisfied a `path_contains` constraint.
    guard.OBS = _ledger({
        "2026-09-07-listpath": ("en-US", [{"role": "AXMenuItem", "title": "Delete",
                                           "path": ["AXWindow["]}], "arrange.window"),
    })
    listy = scoped("2026-09-07-listpath", WINDOW, coverage=False)
    case("a non-string path cannot satisfy a path constraint",
         any("at a path containing" in x for x in pp(listy)), pp(listy))

    #      Round five: a DELIMITER is not a locator. `"["` satisfied "must contain / or [" and then
    #      matched every bracketed path in the record, so `seen` accepted an unrelated element and
    #      the guard certified an absence nobody had located.
    (ab / "2026-09-07-unrelated.json").write_text(json.dumps({
        "id": "2026-09-07-unrelated", "date": D, "host": {"locale": "en-US"},
        "surface": "arrange.track_headers",
        "observations": [{"rows": [
            _row("AXMenuItem", title="Paste", surface="arrange.track_headers",
                 path="AXWindow[Other]/AXMenuItem[Paste]")]}]}), encoding="utf-8")

    guard.OBS = str(ab)        # the `listy` case above repointed it; these records live in `ab`

    def bare_locator(where):
        e = false_absence(HEADERS)
        e["coverage_records"] = {"en-US": "2026-09-07-unrelated"}
        e["coverage_absent"] = {"en-US": where}
        return e

    # Round six: counting word characters was wrong in BOTH directions. `/AX` passed and selected
    # the same unrelated row; the real censuses carry `AXMenuItem[左]` and `AXMenuBarItem[1]`,
    # whose named segments are one character long. The test is structural now — a whole bracketed
    # segment, or two whole `/`-separated components.
    # Round seven: `[ ]` is brackets around nothing and `AXWindow/   /AXButton` has a blank
    # component — counting the GOOD components let the second through on its first and last.
    for bare in ("[", "/", "[]", "//", "/AX", "AX/", "AX", "[ ]", "AXWindow/   /AXButton"):
        case(f"an absence locator of {bare!r} is refused as identifying nothing",
             any("named segment" in x for x in cp(bare_locator(bare))), cp(bare_locator(bare)))
    case("a locator naming a real segment is still accepted",
         cp(bare_locator("AXWindow[Other]")) == [], cp(bare_locator("AXWindow[Other]")))
    # A one-character localized segment is a real locator. `\w{2}` refused these.
    for good in ("[Other]", "AXWindow[Other]/AXMenuItem[Paste]"):
        case(f"a locator of {good!r} is accepted", cp(bare_locator(good)) == [],
             cp(bare_locator(good)))
    case("a one-character segment from the real censuses is a locator",
         guard._is_a_locator("AXMenuItem[左]") and guard._is_a_locator("AXMenuBarItem[1]"), "")
    case("two whole components are a locator, brackets or not",
         guard._is_a_locator("AXOutline/AXRow"), "")
    # The census writes `{_NS:108}` for elements Logic gives no name. Refusing that shape made a
    # real component of a real ko-KR path unusable as a locator.
    case("an unnamed census component is a locator too",
         guard._is_a_locator("AXScrollArea{_NS:108}"), "")
    # Python counts `_` as a word character, so a rule promising a NAME accepted punctuation-only
    # probes. Round eight, 2026-09-07.
    for underscore in ("[_]", "{_}", "_/_"):
        case(f"an underscore-only probe {underscore!r} is not a name",
             not guard._is_a_locator(underscore), "")

    #      A `reason` that is not a string stringifies to something non-empty and passed.
    case("a reason that is not a string is refused",
         any("`reason`" in x for x in sp({"surfaces": ["plugin.window"],
                                          "reason": {"why": "track rail"}})),
         sp({"surfaces": ["plugin.window"], "reason": {"why": "track rail"}}))
    case("a reason that is a real string is accepted",
         sp({"surfaces": ["plugin.window"], "reason": "because"}) == [],
         sp({"surfaces": ["plugin.window"], "reason": "because"}))

    #      A rename cannot be carried, so it has to be LOUD. `build` records what it is dropping.
    scope4 = {"path_contains": "AXWindow[", "reason": "r"}
    gone = {"schema": 2, "labels": {"aLabelTheSwiftNoLongerHas": {
        "evidence_scope": scope4, "roles": ["AXMenuItem"], "match": "contains"}}}
    lost_a = {}
    labels.build(existing=gone, dropped=lost_a)
    case("a label whose author-typed metadata is about to be lost is named, WITH the values",
         lost_a.get("aLabelTheSwiftNoLongerHas") == {"evidence_scope": scope4,
                                                     "roles": ["AXMenuItem"],
                                                     "match": "contains"}, lost_a)
    # `match` is not carried forward — it is derived from the Swift where the Swift can speak — but
    # its FALLBACK is keyed by name too, so a rename reinstates the `exact` default over an author's
    # `contains`. Round three found that live on `arrangeWindowTitleSuffix`, whose product
    # comparison is `hasSuffix`. Accounting for it is the least this can do.
    case("...including `match`, which is lost even though it is not carried",
         "match" in (lost_a.get("aLabelTheSwiftNoLongerHas") or {}), lost_a)
    # The report belongs to the call that produced it. As module state, a second build overwrote the
    # first one's, and a caller holding the first document printed the second's losses beside it.
    lost_b = {}
    labels.build(existing={"schema": 2, "labels": {}}, dropped=lost_b)
    case("a second build does not disturb the first build's report",
         lost_b == {} and lost_a != {}, (lost_a, lost_b))
    case("a caller that asks for no report gets none, and nothing is left behind",
         isinstance(labels.build(existing=gone), dict), "")

    # 17. The document on disk is BYTE-identical to what the generator writes.
    #     Not "parses to the same object" — that is what `main()` already checks, and it is what let
    #     three `json.dump` calls disagree with the tree about indentation until the documented
    #     regeneration command rewrote all 2858 lines of the file without changing a value (#798).
    #     A formatting drift is only visible in the bytes, so this case reads the bytes.
    on_disk_text = (HERE.parent / "docs" / "locale" / "ui-labels.json").read_text(encoding="utf-8")
    rendered = labels.render(json.loads(on_disk_text))
    case("the file on disk is exactly what the writer produces",
         rendered == on_disk_text,
         f"writer emits {len(rendered)} bytes, the file holds {len(on_disk_text)}; "
         f"first difference at "
         + str(next((i for i, (a, b) in enumerate(zip(rendered, on_disk_text)) if a != b), "EOF")))

    # 17b. Swift escapes are DECODED, not copied.
    #      The de-DE application menu-bar item is `Logic\\u{00A0}Pro` — a non-breaking space. A
    #      projection that copied those eight literal characters would disagree with what the
    #      compiled policy matches, and `--check` could never see it: both sides are parsed by this
    #      same function, so they would agree on the wrong value. That is exactly the shape case 17
    #      was written for, one layer down.
    #
    #      The second row is the one a chained `.replace()` gets wrong. `\\\\u{41}` is an escaped
    #      backslash followed by the literal text `u{41}`; decoding `\\\\` first and then scanning
    #      again for `\\u{...}` yields `a\\A`. One left-to-right pass yields `a\\u{41}`.
    for raw, want, why in [
        (r"Logic\u{00A0}Pro", "Logic\u00a0Pro", "a unicode escape becomes the character"),
        (r"a\\u{41}", r"a\u{41}", "an escaped backslash is not re-read as an escape"),
        (r"say \"hi\"", 'say "hi"', "an escaped quote survives"),
        ("plain", "plain", "an unescaped string is untouched"),
    ]:
        case(f"Swift escape: {why}", labels._unescape(raw) == want,
             f"{raw!r} -> {labels._unescape(raw)!r}, want {want!r}")

    # 17c. And the fix reaches the real policy: the de-DE variant in the tree holds a real U+00A0.
    _app = labels.from_swift()["applicationMenuBarItem"]
    case("the de-DE application menu-bar variant carries a real non-breaking space",
         any("\u00a0" in v for v in _app["variants"]),
         f"variants={_app['variants']!r}")

    # 18. The real document is clean.
    proc = subprocess.run([sys.executable, str(HERE / "check-locale-labels-json.py")], capture_output=True, text=True)
    case("repository is clean", proc.returncode == 0, proc.stdout.strip()[:200])

    # The ledger speaks BCP-47 and the corpus is keyed by Logic's `.lproj`. Seven of the ten agree
    # by accident; Chinese does not. Splitting on the hyphen gives `zh`, which is not a corpus
    # Logic has, and `is_absent` REFUSES an absence claim over one nobody built -- a refusal
    # `_apple_ships` used to swallow with a bare `except` and read as "Apple ships nothing". Every
    # Chinese label answered unmeasured, and widening `supported_locales` to ten would have written
    # 334 gaps that are not there.
    case("zh-CN maps to the lproj Logic ships", labels._locale_code("zh-CN") == "zh_CN",
         f"got {labels._locale_code('zh-CN')!r}")
    case("zh-TW maps to the lproj Logic ships", labels._locale_code("zh-TW") == "zh_TW",
         f"got {labels._locale_code('zh-TW')!r}")
    case("the script subtags map the same way",
         (labels._locale_code("zh-Hans"), labels._locale_code("zh-Hant")) == ("zh_CN", "zh_TW"),
         "zh-Hans/zh-Hant did not map to the Chinese lproj names")
    case("every other locale is still its language subtag",
         all(labels._locale_code(i) == e for i, e in
             (("en-US", "en"), ("ko-KR", "ko"), ("ja-JP", "ja"), ("de-DE", "de"),
              ("es-ES", "es"), ("fr-FR", "fr"), ("it-IT", "it"), ("pt-BR", "pt"))),
         "a non-Chinese identifier stopped being its language subtag")
    _chinese = {"canonical": "File", "variants": ["\u6587\u4ef6", "\u6a94\u6848"]}
    case("a label whose Chinese Apple ships reads as derived, not unmeasured",
         labels._apple_ships(_chinese, "zh-CN") and labels._apple_ships(_chinese, "zh-TW"),
         "Chinese read as unmeasured for a string Apple ships")
    # `xx-XX` answers False either way, so asserting that proves nothing about the handler. The
    # property is narrower: a MISSING CORPUS is tolerated and a programming error is not. A bare
    # `except` cannot tell those apart, which is how a mistyped locale code came to read as "Apple
    # ships nothing" instead of stopping.
    labels._apple_ships(_chinese, "zh-CN")          # prime the module cache
    _canon = labels._CANON_CACHE.get("canon")
    if _canon is None:
        case("the canon module loads so the handler can be driven", False, "no canon module")
    else:
        _real = _canon.ships_up_to_case
        def _boom(*_args, **_kwargs):
            raise TypeError("not a corpus problem")
        _canon.ships_up_to_case = _boom
        try:
            labels._apple_ships(_chinese, "zh-CN")
            swallowed = True
        except TypeError:
            swallowed = False
        finally:
            _canon.ships_up_to_case = _real
        case("a programming error is not read as Apple shipping nothing", not swallowed,
             "a bare except swallowed a TypeError and answered False")

    # #981. `_apple_ships` compared bytes, and every match mode the ledger records ignores case, so a
    # member equal to Apple's row up to case read as unshipped. `mixerNamedElement`'s canonical is
    # `mixer` and a German Logic ships `Mixer`. The control comes first and in the same run: if the
    # German corpus ever carried `mixer` byte for byte, the case below would pass without saying
    # anything about case.
    if _canon is not None:
        _de = [source for source, block in (_canon.load_manifest().get("sources") or {}).items()
               if "de" in (block.get("locales") or [])]
        case("the German corpus does not carry `mixer` byte for byte, so the next case is about case",
             bool(_de) and all(_canon.is_absent(source, "de", "mixer") for source in _de),
             f"de sources {_de}: `mixer` is present exactly, or no German corpus was found")
        case("a member Apple ships only in another case reads as shipped",
             labels._apple_ships({"canonical": "mixer", "variants": []}, "de-DE"),
             "`mixer` read as unshipped in de-DE, where Logic ships `Mixer`")
        # Only case is forgiven. Decoration, a missing letter and a different word are all still
        # strings Apple does not ship.
        for _other in ("Mixer:", "mixr", "Mischer"):
            case(f"{_other!r} differs from Apple's row by more than case and reads as unshipped",
                 not labels._apple_ships({"canonical": _other, "variants": []}, "de-DE"),
                 f"{_other!r} read as shipped in de-DE")
        # The credit comes from `build`'s pinned string comparison, never from the absence set:
        # a 32-bit prefix answers presence wrongly on a collision, which the review of #991
        # reproduced. With the absence set made to say "present" for everything, a string Apple
        # does not ship must still read as unshipped.
        _real_absent = _canon.is_absent
        _canon.is_absent = lambda *_a, **_k: False
        try:
            _credited = labels._apple_ships({"canonical": "Mischer", "variants": []}, "de-DE")
        finally:
            _canon.is_absent = _real_absent
        case("a credit is not read from the 32-bit absence set", not _credited,
             "`Mischer` read as shipped once the absence set said everything is present")
        # Unreadable is not absent: without the ledger index the answer is an error, not
        # "Apple ships nothing".
        import tempfile as _tempfile
        with _tempfile.TemporaryDirectory() as _empty:
            _saved = _canon.LEDGER_DIR
            _canon.LEDGER_DIR = _empty
            try:
                labels._apple_ships({"canonical": "mixer", "variants": []}, "de-DE")
                _raised = False
            except _canon.CanonError:
                _raised = True
            finally:
                _canon.LEDGER_DIR = _saved
        case("a missing ledger index raises rather than reading as Apple shipping nothing",
             _raised, "`_apple_ships` answered without docs/canon/ledger/casefold.tsv")

    if failures:
        for f in failures:
            print(f"FAIL {f}")
        return 1
    # THE ENTRY POINT. Everything above calls the helpers; nothing ran the guard, and
    # `Scripts/mutation-sweep-guard-tests.py` measured on 2026-09-18 that a `main()` returning 0
    # without calling them left this suite green. `LPM_OBSERVATIONS_DIR` is the seam.
    import subprocess as _sp
    here = os.path.dirname(os.path.abspath(__file__))
    with tempfile.TemporaryDirectory() as tmp:
        with open(os.path.join(tmp, "2026-01-01-x.json"), "w", encoding="utf-8") as handle:
            handle.write('{"id":"2026-01-01-x","date":"2026-01-01","schema":3}\n')
        bad = _sp.run([sys.executable, os.path.join(here, "check-locale-labels-json.py")],
                      capture_output=True, text=True,
                      env=dict(os.environ, LPM_OBSERVATIONS_DIR=tmp))
        case("the entry point refuses a records directory that cannot support the ledger",
             bad.returncode == 1, (bad.stdout + bad.stderr).strip()[:200])

    # #1939: the attribute a variant was measured on must be one the product reads. The fr-FR Record
    # entry as it shipped in v3.22.0: the head of the checkbox's AXHelp, while the finder reads
    # AXTitle and AXDescription — whose value, in the same census row, is `Enregistrer`.
    fr_help = "Enregistrement   R, Bouton Enregistrer\u00a0. enregistre sur la piste sélectionnée. "
    guard.OBS = _ledger({"2026-09-05-fr": ("fr-FR", [_row("AXCheckBox", description="Enregistrer",
                                                          help=fr_help)])})
    rec = _entry(["Enregistrement"], {"Enregistrement": _prov(
        record="2026-09-05-fr", locale="fr-FR", observed=fr_help, role="AXCheckBox",
        attribute="help", match="contains")}, U, canonical="Record", declared=("AXCheckBox",),
        reads=("title", "description"))
    problems = guard.provenance_problems("syntheticUnderivedLabel", rec)
    case("#1939: a Record variant read off AXHelp is refused when the product reads title/description",
         any("was read on 'help'" in x for x in problems), problems)
    fixed = _entry(["Enregistrer"], {"Enregistrer": _prov(
        record="2026-09-05-fr", locale="fr-FR", observed="Enregistrer", role="AXCheckBox",
        attribute="description", match="contains")}, U, canonical="Record", declared=("AXCheckBox",),
        reads=("title", "description"))
    problems = guard.provenance_problems("syntheticUnderivedLabel", fixed)
    case("#1939: ...and the description the record carried is accepted", problems == [], problems)
    undeclared = dict(fixed)
    undeclared.pop("reads")
    problems = guard.provenance_problems("syntheticUnderivedLabel", undeclared)
    case("#1939: a label with provenance must declare `reads`",
         any("`reads`" in x for x in problems), problems)
    # A word inside a help sentence is not a token of it: `음소거` inside `음소거하고`.
    ko_help = "프리 템포 녹음. 녹음하는 동안 기존 콘텐츠를 음소거하고 스마트 템포 분석을 수행합니다."
    guard.OBS = _ledger({"2026-09-05-ko": ("ko-KR", [_row("AXCheckBox", help=ko_help)])})
    mute = _entry(["음소거"], {"음소거": _prov(record="2026-09-05-ko", observed=ko_help,
                                            role="AXCheckBox", attribute="help", match="contains")},
                  U, canonical="Mute", declared=("AXCheckBox",))
    problems = guard.provenance_problems("syntheticUnderivedLabel", mute)
    case("containment against help must land on whole words",
         any("part of a word" in x for x in problems), problems)
    case("token_in: whole words, CJK without spaces",
         guard.token_in("Bouton Mute . coupe", "mute") and not guard.token_in("Muted track", "mute")
         and guard.token_in("点按被占用的插槽来打开该插件", "打开"), "")

    # The control, against the repository's own records.
    ok = _sp.run([sys.executable, os.path.join(here, "check-locale-labels-json.py")],
                 capture_output=True, text=True)
    case("and accepts the repository's own records",
         ok.returncode == 0, (ok.stdout + ok.stderr).strip()[:200])

    # The version axis and the census tool have suites of their own -- guard, then the same scenario
    # against a mutant of the guard -- and they run HERE so the one test list CI already runs for the
    # ledger carries them: a suite nobody lists is a guard nobody has seen fail.
    for suite in ("test_locale_version_axis.py", "test_locale_census.py"):
        proc = _sp.run([sys.executable, os.path.join(here, suite)], capture_output=True, text=True)
        case(f"{suite} passes", proc.returncode == 0, (proc.stdout + proc.stderr).strip()[-300:])

    if failures:
        for f in failures:
            print(f"FAIL {f}")
        return 1
    print(f"{ran[0]} case(s) pass: a claim needs an element, an attribute and a role — a string in a blob is not a sighting")
    return 0


if __name__ == "__main__":
    sys.exit(main())
