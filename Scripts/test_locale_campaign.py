#!/usr/bin/env python3
"""Prove the campaign's offline half can fail — the proposer and the record filer.

The proposer is the step that turns a census into provenance, so a wrong rule here writes false
evidence into the ledger with a guard-passing shape. Each case plants one wrong shape and requires
the right refusal: a substring that is a different command, a string on an element of the wrong
role, a locale the census cannot prove, a surface with no record to cite.
"""
import importlib.util
import json
import os
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent


def load(name, filename):
    # The campaign tools live in Scripts/observations/ beside the other reverify runners; this test
    # sits at Scripts/ because that is where run-repo-guards.py discovers `test_*.py`.
    spec = importlib.util.spec_from_file_location(name, HERE / "observations" / filename)
    m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m); return m


propose = load("locale_propose", "locale-propose.py")
_gspec = importlib.util.spec_from_file_location("locale_guard", HERE / "check-locale-labels-json.py")
guard = importlib.util.module_from_spec(_gspec); _gspec.loader.exec_module(guard)
records = load("locale_campaign_records", "locale_campaign_records.py")
align = load("locale_align", "locale-align.py")

HOST = {"app": "Logic Pro", "version": "12.3", "build": "6674", "locale": "ko-KR", "os": "macOS 26.3 (25D125)"}


def row(role, path, **strings):
    r = {"surface": "arrange.menus" if path.startswith("AXMenuBar") else "arrange.window",
         "path": path, "role": role, "title": None, "description": None, "help": None, "value": None, "identifier": None}
    r.update(strings); return r


def census(rows, locale="ko-KR"):
    return {"host": dict(HOST, locale=locale, process="vnode-v1:" + "a" * 64), "menu_bar": [], "census": rows}


def labels(_match="exact", **sets):
    """A synthetic ledger. `_match` is what every label in it DECLARES.

    It is a parameter because the declaration is now authoritative: the proposer used to guess the
    mode from the label's NAME and write that guess over whatever the document said, and a fixture
    could therefore declare `exact` and still be matched by containment. Making these agree is what
    that fix costs, and a fixture whose declaration does not mean anything is a fixture testing a
    rule the product does not have."""
    return {"schema": 2, "supported_locales": ["en-US", "ko-KR", "ja-JP"], "labels": {
        k: {"canonical": v[0], "variants": v[1], "rationale": "r", "match": _match,
            "reads": ["title", "description", "help", "value"],
            "coverage": {"en-US": "unmeasured", "ko-KR": "unmeasured", "ja-JP": "unmeasured"}}
        for k, v in sets.items()}}


def write(tmp, doc):
    p = Path(tmp) / "ui-labels.json"; p.write_text(json.dumps(doc, ensure_ascii=False), encoding="utf-8"); return str(p)


def inline_record(directory, observation, suffix="fixture"):
    """One hand-written observation. A generated ID also needs independently bound raw evidence."""
    surface = observation["surface"]
    rid = f"2026-09-05-ko-KR-{surface.replace('.', '-')}-{suffix}"
    rec = {"id": rid, "date": "2026-09-05", "host": dict(HOST, locale="ko-KR"),
           "surface": surface, "observations": [observation]}
    (directory / f"{rid}.json").write_text(json.dumps(rec, ensure_ascii=False), encoding="utf-8")
    return rid


def main():
    failures = []
    ran = [0]

    def case(name, cond, detail):
        ran[0] += 1
        if not cond: failures.append(f"{name}: {detail}")
    tmp = tempfile.mkdtemp()
    cpath = str(Path(tmp) / "census.json")

    # 1. A menu item is matched EXACTLY: "끔" must not be backed by "사이클 끔", which is a different command.
    json.dump(census([row("AXMenuItem", "AXMenuBar/AXMenuBarItem[녹음]/AXMenu/AXMenuItem[사이클 끔]", title="사이클 끔")]), open(cpath, "w"))
    _, _, props, _ = propose.main(cpath, write(tmp, labels(automationModeOff=("off", ["끔"]))))
    case("substring of a different command is not proposed", "automationModeOff" not in props, props)

    # 2. ...but the exact item is.
    json.dump(census([row("AXMenuItem", "AXMenuBar/AXMenuBarItem[Mix]/AXMenu/AXMenuItem[끔]", title="끔")]), open(cpath, "w"))
    _, _, props, _ = propose.main(cpath, write(tmp, labels(automationModeOff=("off", ["끔"]))))
    case("exact item is proposed", "automationModeOff" in props, props)

    # 3. A help KEYWORD is matched by containment — that is how the product reads it.
    json.dump(census([row("AXButton", "AXWindow/AXGroup/AXButton", help="입력 슬롯. 채널 스트립 입력 소스를 선택합니다")]), open(cpath, "w"))
    _, _, props, _ = propose.main(cpath, write(tmp, labels("contains", inputSlotHelpKeyword=("input slot", ["입력 슬롯"]))))
    case("help keyword matched by containment", "inputSlotHelpKeyword" in props, props)

    # 4. ROLE GATING: "Edit" on a menu-bar item backs editMenuBar and NOT markerListEditMenuButton.
    json.dump(census([row("AXMenuBarItem", "AXMenuBar/AXMenuBarItem[편집]", title="편집")]), open(cpath, "w"))
    _, _, props, unmatched = propose.main(cpath, write(tmp, labels(
        editMenuBar=("Edit", ["편집"]), markerListEditMenuButton=("Edit", ["편집"]))))
    case("menu-bar item backs the menu-bar label", "editMenuBar" in props, props)
    case("menu-bar item does not back a menu BUTTON label", "markerListEditMenuButton" not in props, props)
    case("the wrong-role match is reported, not silently dropped", "markerListEditMenuButton" in unmatched, unmatched)

    # 5. --apply writes provenance only where the surface has a record, and cites THAT record.
    json.dump(census([row("AXMenuItem", "AXMenuBar/AXMenuBarItem[파일]/AXMenu/AXMenuItem[내보내기]", title="내보내기")]), open(cpath, "w"))
    lp = write(tmp, labels(exportMenuItem=("Export", ["내보내기"])))
    _, _, props, _ = propose.main(cpath, lp)
    n_prov, n_cov = propose.apply(lp, json.load(open(cpath)), props, {"arrange.menus": "2026-09-05-ko-KR-arrange-menus-census"})
    doc = json.load(open(lp, encoding="utf-8"))
    block = (doc["labels"]["exportMenuItem"].get("provenance") or {}).get("내보내기") or {}
    case("apply wrote one block", n_prov == 1, (n_prov, n_cov))
    case("block cites the surface's record", block.get("record") == "2026-09-05-ko-KR-arrange-menus-census", block)
    case("block's observed contains the variant", "내보내기" in block.get("observed", ""), block)
    case("block's locale is the census locale", block.get("locale") == "ko-KR", block)

    # 5b. THE INTEGRATION. Everything above checks what the proposer writes; this checks that the
    #     GUARD accepts it. The two encode one contract in two places, and the moment they disagree
    #     a campaign fills the ledger with blocks that are refused on arrival.
    #
    #     This is not hypothetical. `match` was decided here from the label's NAME and there from the
    #     Swift call sites, and measured against each other the name rule was wrong for 23 of the 31
    #     sets the product reads with `containsAny` — every one proposed as `exact` and refused.
    for label_name, canonical, variant, text, mode, ax_role, ax_path in (
            ("exportMenuItem", "Export", "내보내기", "내보내기", "exact",
             "AXMenuItem", "AXMenuBar/AXMenuBarItem[F]/AXMenu/AXMenuItem[내보내기]"),
            # An AXButton, because the proposer gates `*Button` labels on button-shaped roles and
            # would rightly refuse this string on a menu item.
            ("trackSoloButton", "Solo", "솔로", "솔로 설정", "contains",
             "AXButton", "AXWindow/AXButton[솔로]")):
        obs = Path(tempfile.mkdtemp())
        observed = row(ax_role, ax_path, title=text)
        surface = observed["surface"]
        rid = inline_record(obs, observed)
        unbound = inline_record(obs, observed, "census")
        json.dump(census([observed]), open(cpath, "w"))
        source_labels = labels(**{label_name: (canonical, [variant])})
        lp = write(tmp, source_labels)
        _, _, props, _ = propose.main(cpath, lp)
        # `apply` now reads the cited record — for its DATE, which a provenance block must match —
        # so it needs the same records directory the guard checks against. It used to stamp
        # `today`, which passed only while a campaign ran on the day its census was written; the
        # clock rolled past midnight during one and this test is what said so.
        # BOTH module objects. This file loads its own copy of the guard for the assertion below,
        # and the proposer loads a separate one for its own use — pointing only at this file's copy
        # left `apply` reading the real repository's records, which is the same "two ways of
        # finding a record" the proposer's own comment warns about, one level up.
        saved_apply, guard.OBS = guard.OBS, str(obs)
        saved_prop, propose._GUARD.OBS = propose._GUARD.OBS, str(obs)
        try:
            refused = propose.apply(lp, json.load(open(cpath)), props, {surface: unbound})
            case(f"{label_name}: an unbound census cannot supply even a real inline observation",
                 refused == (0, 0) and json.load(open(lp)) == labels(mode, **{label_name: (canonical, [variant])}),
                 refused)
            propose.apply(write(tmp, source_labels), json.load(open(cpath)), props, {surface: rid})
        finally:
            guard.OBS = saved_apply
            propose._GUARD.OBS = saved_prop
        entry = json.load(open(lp, encoding="utf-8"))["labels"][label_name]
        block = (entry.get("provenance") or {}).get(variant) or {}
        case(f"{label_name}: the proposer declares the match the product uses",
             block.get("match") == mode, block)
        case(f"{label_name}: `observed` is the whole value, not a clipped one",
             block.get("observed") == text, block)
        case(f"{label_name}: the label declares the role it was read on",
             entry.get("roles") == [ax_role], entry)
        saved, guard.OBS = guard.OBS, str(obs)
        try:
            problems = guard.provenance_problems(label_name, entry)
        finally:
            guard.OBS = saved
        case(f"{label_name}: the GUARD accepts what the proposer wrote", problems == [], problems)

    # 5c. The same integration for the COVERAGE branch, which writes when the CANONICAL is what the
    #     census saw. It is a separate code path in the proposer and it was missing
    #     `coverage_attributes` — caught only by running a real campaign and having the guard refuse
    #     the result. A path with no integration case is a path that gets found in production.
    obs = Path(tempfile.mkdtemp())
    observed = row("AXButton", "AXWindow/AXButton[Solo]", title="Solo")
    rid = inline_record(obs, observed)
    json.dump(census([observed]), open(cpath, "w"))
    lp = write(tmp, labels(soloButton=("Solo", [])))
    _, _, props, _ = propose.main(cpath, lp)
    # `apply` resolves the cited record now — for its date, and to refuse a citation that names one
    # which does not exist — so it needs this block's records directory, exactly as the provenance
    # integration above does.
    saved_cov, propose._GUARD.OBS = propose._GUARD.OBS, str(obs)
    try:
        _, n_cov = propose.apply(lp, json.load(open(cpath)), props, {"arrange.window": rid})
    finally:
        propose._GUARD.OBS = saved_cov
    entry = json.load(open(lp, encoding="utf-8"))["labels"]["soloButton"]
    case("a canonical match writes a coverage citation", n_cov == 1, entry)
    for field in ("coverage_records", "coverage_roles", "coverage_attributes"):
        case(f"coverage names its {field.split('_')[1]}", (entry.get(field) or {}).get("ko-KR"), entry)
    saved, guard.OBS = guard.OBS, str(obs)
    try:
        problems = guard.coverage_problems("soloButton", entry, ("en-US", "ko-KR", "ja-JP"),
                                           ("measured", "identifier", "unmeasured", "retired"))
    finally:
        guard.OBS = saved
    case("the GUARD accepts the coverage the proposer wrote", problems == [], problems)

    # 5d. A label whose NAME SHAPE gives no role hint had every role accepted, and `apply` then
    #     promoted whatever the census hit into the label's `roles`. On the first real campaign that
    #     wrote 11 citations and the list is its own indictment: barSliderLabel backed by an
    #     AXMenuItem, trackRecordEnableCheckbox by an AXMenuBarItem, the transport controls by menu
    #     items — Logic's menus carry the same words. That is the shared-string collision the guard
    #     exists to refuse, arriving through the tool that fills the guard's data in.
    json.dump(census([row("AXMenuItem", "AXMenuBar/AXMenuBarItem[View]/AXMenu/AXMenuItem[View]",
                          title="View")]), open(cpath, "w"))
    lp = write(tmp, labels(pluginWindowViewSwitcher=("View", [])))
    _, _, props, _ = propose.main(cpath, lp)
    n_prov, n_cov = propose.apply(lp, json.load(open(cpath)), props,
                                  {"arrange.menus": "2026-09-05-ko-KR-arrange-menus-census"})
    entry = json.load(open(lp, encoding="utf-8"))["labels"]["pluginWindowViewSwitcher"]
    case("an unconstrained role is proposed but never written", (n_prov, n_cov) == (0, 0),
         (n_prov, n_cov))
    case("...and the label acquires no role from it", entry.get("roles") is None, entry)
    case("...nor a coverage citation", entry.get("coverage_records") is None, entry)

    # ...but once a person DECLARES the roles, the same census does write.
    #
    # With a record that CONTAINS the row. The earlier version of this case cited the repository's
    # real ko-KR menus census while feeding a one-row synthetic census, and those two disagree —
    # the real record has `보기` where this fixture says `View`. `apply` now asks the guard whether
    # the cited record backs the sighting, so the mismatch is refused instead of writing a citation
    # the guard would later reject. The fixture was wrong; the refusal is right. Raised by review
    # 2026-09-06.
    obs_view = Path(tempfile.mkdtemp())
    rid_view = "2026-09-05-ko-KR-arrange-menus-fixture"
    json.dump({"id": rid_view, "date": "2026-09-05", "host": dict(HOST, locale="ko-KR"),
               "observations": [{"role": "AXMenuItem", "title": "View"}]},
              open(obs_view / f"{rid_view}.json", "w", encoding="utf-8"), ensure_ascii=False)
    doc = json.load(open(lp, encoding="utf-8"))
    doc["labels"]["pluginWindowViewSwitcher"]["roles"] = ["AXMenuItem"]
    open(lp, "w", encoding="utf-8").write(json.dumps(doc, ensure_ascii=False))
    _, _, props, _ = propose.main(cpath, lp)
    saved_view, propose._GUARD.OBS = propose._GUARD.OBS, str(obs_view)
    try:
        _, n_cov = propose.apply(lp, json.load(open(cpath)), props,
                                 {"arrange.menus": rid_view})
    finally:
        propose._GUARD.OBS = saved_view
    case("a declared role unblocks the write", n_cov == 1, n_cov)

    # 5d. ...and a record that does NOT contain the row writes nothing. Records are found by
    #     SURFACE, so the census on the command line and the record cited for it are two different
    #     files matched on a label — a census whose surface says `arrange.menus` says nothing about
    #     whether THAT record saw THIS row. Writing anyway produced a block the guard refuses, which
    #     leaves the ledger invalid after it has been mutated: the wrong end of the transaction, and
    #     the same shape as 6b one layer down. Raised by review 2026-09-06, which proved it by
    #     proposing from a synthetic census against a real record.
    obs_wrong = Path(tempfile.mkdtemp())
    rid_wrong = "2026-09-05-ko-KR-arrange-menus-different-row"
    json.dump({"id": rid_wrong, "date": "2026-09-05", "host": dict(HOST, locale="ko-KR"),
               "observations": [{"role": "AXMenuItem", "title": "보기"}]},
              open(obs_wrong / f"{rid_wrong}.json", "w", encoding="utf-8"), ensure_ascii=False)
    lp = write(tmp, labels(pluginWindowViewSwitcher=("View", [])))
    doc = json.load(open(lp, encoding="utf-8"))
    doc["labels"]["pluginWindowViewSwitcher"]["roles"] = ["AXMenuItem"]
    open(lp, "w", encoding="utf-8").write(json.dumps(doc, ensure_ascii=False))
    _, _, props_wrong, _ = propose.main(cpath, lp)
    assert props_wrong, "the fixture must propose something, or the case below asserts nothing"
    saved_wrong, propose._GUARD.OBS = propose._GUARD.OBS, str(obs_wrong)
    try:
        counts_wrong = propose.apply(lp, json.load(open(cpath)), props_wrong,
                                     {"arrange.menus": rid_wrong})
    finally:
        propose._GUARD.OBS = saved_wrong
    entry_wrong = json.load(open(lp, encoding="utf-8"))["labels"]["pluginWindowViewSwitcher"]
    case("a record that does not contain the row writes nothing", counts_wrong == (0, 0), counts_wrong)
    case("...and leaves no coverage citation behind",
         not entry_wrong.get("coverage_records"), entry_wrong)

    # 5e. `observed` must be the value the GUARD will re-derive, not the one this tool happened to
    #     match. The guard scans the cited record and takes the FIRST row that matches, so under
    #     `contains` a record ordered `입력 슬롯` then `입력 슬롯 (스테레오)` hands it the short one
    #     while the census may have supplied the long one — and the block is then refused for an
    #     `observed` mismatch, after the ledger has been written. Named by review 2026-09-06.
    #
    #     It must be the VARIANT that matches, not the canonical: only the provenance branch writes
    #     `observed`, and a first cut of this case matched the canonical, took the coverage branch,
    #     and asserted nothing about the field it was written for.
    obs_order = Path(tempfile.mkdtemp())
    rid_order = "2026-09-05-ko-KR-arrange-window-ordered"
    json.dump({"id": rid_order, "date": "2026-09-05", "host": dict(HOST, locale="ko-KR"),
               "observations": [{"role": "AXButton", "title": "입력 슬롯"},
                                {"role": "AXButton", "title": "입력 슬롯 (스테레오)"}]},
              open(obs_order / f"{rid_order}.json", "w", encoding="utf-8"), ensure_ascii=False)
    # The census supplies the LONGER string, so a tool quoting its own row would write that one.
    json.dump(census([row("AXButton", "AXWindow/AXButton[in]", title="입력 슬롯 (스테레오)")]),
              open(cpath, "w"))
    lp = write(tmp, labels("contains", inputSlotHelpKeyword=("input slot", ["입력 슬롯"])))
    _, _, props_order, _ = propose.main(cpath, lp)
    assert any(h["string"] == "입력 슬롯" for h in props_order.get("inputSlotHelpKeyword", [])), (
        "the fixture must propose the VARIANT, or the provenance branch never runs")
    saved_order, propose._GUARD.OBS = propose._GUARD.OBS, str(obs_order)
    try:
        n_prov_order, _ = propose.apply(lp, json.load(open(cpath)), props_order,
                                        {"arrange.window": rid_order})
    finally:
        propose._GUARD.OBS = saved_order
    e_order = json.load(open(lp, encoding="utf-8"))["labels"]["inputSlotHelpKeyword"]
    block = (e_order.get("provenance") or {}).get("입력 슬롯") or {}
    case("a provenance block was written at all", n_prov_order == 1 and bool(block),
         (n_prov_order, e_order))
    case("`observed` is the value the guard re-derives, not the census row",
         block.get("observed") == "입력 슬롯", block.get("observed"))
    saved_g, guard.OBS = guard.OBS, str(obs_order)
    try:
        problems_order = guard.provenance_problems("inputSlotHelpKeyword", e_order)
    finally:
        guard.OBS = saved_g
    case("...and the guard accepts what was written", problems_order == [], problems_order)

    # 6b. ...and nothing when the surface names a record that does not EXIST. Checking the id was
    #     truthy let a dangling citation through with an empty date, and the guard then refused the
    #     ledger after it had been mutated — the wrong end of the transaction. Raised by review
    #     2026-09-06, and introduced by taking the date from the record: before that the date was
    #     always well-formed and a missing record could only be caught downstream.
    # The census and the proposals are rebuilt HERE rather than reused: the `props` in scope came
    # from a different census, so an assertion using them would pass because nothing was proposed
    # at all — a case that cannot fail, in a test written to catch a check that cannot fail. Caught
    # by mutation-testing this very case: removing the rule under test changed nothing.
    json.dump(census([row("AXMenuItem", "AXMenuBar/AXMenuBarItem[F]/AXMenu/AXMenuItem[내보내기]",
                          title="내보내기")]), open(cpath, "w"))
    lp = write(tmp, labels(exportMenuItem=("Export", ["내보내기"])))
    _, _, dangling_props, _ = propose.main(cpath, lp)
    assert dangling_props, "the fixture must propose something, or the case below asserts nothing"
    n_prov, n_cov = propose.apply(lp, json.load(open(cpath)), dangling_props,
                                  {"arrange.menus": "2026-09-05-a-record-nobody-wrote"})
    entry = json.load(open(lp, encoding="utf-8"))["labels"]["exportMenuItem"]
    case("a record that does not exist writes nothing", (n_prov, n_cov) == (0, 0), (n_prov, n_cov))
    case("...and leaves no dangling citation", not entry.get("provenance")
         and not entry.get("coverage_records"), entry)

    # 6c. A record that RESOLVES but carries no date is valid evidence for COVERAGE, which has no
    #     date field, and must not be skipped. The first cut asked resolution and date validity as
    #     one question and dropped it. Raised by review 2026-09-06 — the fix for 6b introduced this.
    obs_nodate = Path(tempfile.mkdtemp())
    rid_nodate = "2026-09-05-ko-KR-arrange-window-nodate"
    json.dump({"id": rid_nodate, "host": dict(HOST, locale="ko-KR"),
               "observations": [{"role": "AXButton", "title": "Solo"},
                                {"role": "AXButton", "title": "솔로"}]},
              open(obs_nodate / f"{rid_nodate}.json", "w", encoding="utf-8"), ensure_ascii=False)
    # The fixture carries the canonical AND a variant, so the two branches are separable: coverage
    # comes from the canonical row and provenance would come from the variant row. An earlier cut
    # used a variant-free label, and then `n_prov == 0` held whatever the date rule did — the case
    # could not fail. Raised by review 2026-09-06.
    json.dump(census([row("AXButton", "AXWindow/AXButton[Solo]", title="Solo"),
                      row("AXButton", "AXWindow/AXButton[Solo2]", title="솔로")]), open(cpath, "w"))
    lp = write(tmp, labels(soloButton=("Solo", ["솔로"])))
    _, _, nodate_props, _ = propose.main(cpath, lp)
    assert any(h["string"] == "솔로" for h in nodate_props.get("soloButton", [])), (
        "the fixture must propose the VARIANT, or the provenance case below asserts nothing")
    saved_nd, propose._GUARD.OBS = propose._GUARD.OBS, str(obs_nodate)
    try:
        n_prov, n_cov = propose.apply(lp, json.load(open(cpath)), nodate_props,
                                      {"arrange.window": rid_nodate})
    finally:
        propose._GUARD.OBS = saved_nd
    case("a dateless record still backs COVERAGE", n_cov == 1, (n_prov, n_cov))
    case("...and writes no provenance from it", n_prov == 0, (n_prov, n_cov))

    # 6d. Resolution means a RECORD, not merely parseable JSON. A list is not None and passed, and
    #     both branches then crashed dereferencing it. Raised by review 2026-09-06.
    obs_bad = Path(tempfile.mkdtemp())
    rid_bad = "2026-09-05-ko-KR-arrange-window-notadict"
    json.dump(["not", "a", "record"], open(obs_bad / f"{rid_bad}.json", "w", encoding="utf-8"))
    lp = write(tmp, labels(soloButton=("Solo", ["솔로"])))
    _, _, bad_props, _ = propose.main(cpath, lp)
    assert bad_props, "the fixture must propose something, or the case below asserts nothing"
    saved_bad, propose._GUARD.OBS = propose._GUARD.OBS, str(obs_bad)
    try:
        counts = propose.apply(lp, json.load(open(cpath)), bad_props, {"arrange.window": rid_bad})
    except AttributeError as exc:
        counts = f"crashed: {exc}"
    finally:
        propose._GUARD.OBS = saved_bad
    case("a record that is not an object writes nothing", counts == (0, 0), counts)

    # 6. --apply writes NOTHING when the surface has no record — a citation to nothing is refused upstream.
    lp = write(tmp, labels(exportMenuItem=("Export", ["내보내기"])))
    n_prov, _ = propose.apply(lp, json.load(open(cpath)), props, {})
    case("no record, no provenance", n_prov == 0 and not json.load(open(lp))["labels"]["exportMenuItem"].get("provenance"), n_prov)

    # 7. A canonical-only match becomes a coverage citation, not a provenance block.
    json.dump(census([row("AXMenuItem", "AXMenuBar/AXMenuBarItem[File]/AXMenu/AXMenuItem[Export]", title="Export")], locale="en-US"), open(cpath, "w"))
    lp = write(tmp, labels(exportMenuItem=("Export", ["내보내기"])))
    _, _, props, _ = propose.main(cpath, lp)
    n_prov, n_cov = propose.apply(lp, json.load(open(cpath)), props, {"arrange.menus": "2026-09-05-en-US-arrange-menus-census"})
    e = json.load(open(lp))["labels"]["exportMenuItem"]
    case("canonical match cites coverage", n_cov == 1 and e["coverage"]["en-US"] == "measured"
         and e.get("coverage_records", {}).get("en-US") == "2026-09-05-en-US-arrange-menus-census", e)

    # 8. The record filer refuses a census whose locale it cannot prove.
    json.dump(census([], locale="unknown"), open(cpath, "w"))
    case("unknown locale refuses", records.main(cpath, tmp, False) == 2, "filed records for an unprovable locale")

    # 8b. A generated record carries what check-canon-citations demands of a record joining the tree:
    # a citation (with its value) for each string Apple ships, and one absence proof for the rest.
    # Read the pinned ledger directly. A newer capture can supersede the
    # unsuffixed file on the same day, and old records predate citations.
    canon = records._load_canon()
    shipped = next(text for (source, locale, text), (exact, _) in canon.load_presence_ledger().items()
                   if locale == "ko" and exact == canon.SHIPS and not text.isascii() and text.isalpha()
                   and (locale, canon.short_digest(text)) in canon.load_value_index(source))
    gspec_ = importlib.util.spec_from_file_location("canon_groups_for_test", HERE / "canon_groups.py")
    groups_ = importlib.util.module_from_spec(gspec_); gspec_.loader.exec_module(groups_)
    absent_text = "Spur-zzq 4711 Fixture Track"
    observed = census([row("AXMenuItem", "AXMenuBar/AXMenuBarItem[a]/AXMenu/AXMenuItem[x]", title=shipped),
                       row("AXMenuItem", "AXMenuBar/AXMenuBarItem[a]/AXMenu/AXMenuItem[y]", title=absent_text)])
    observed["census"].append(dict(surface="arrange.window", role="AXWindow", path="AXWindow", identifier="project"))
    gspec = importlib.util.spec_from_file_location("canon_guard_for_records", HERE / "check-canon-citations.py")
    canon_guard = importlib.util.module_from_spec(gspec); gspec.loader.exec_module(canon_guard)

    def guard_failures(mutate=None):
        out_repo = tempfile.mkdtemp()
        Path(out_repo, ".git").mkdir()
        records._module("census_evidence").retain_live_menu(out_repo, observed)
        Path(cpath).write_text(json.dumps(observed), encoding="utf-8")
        saved = records.canon_blocks
        if mutate:
            records.canon_blocks = mutate
        try:
            rc = records.main(cpath, out_repo, True)
        finally:
            records.canon_blocks = saved
        found = []
        path = Path(out_repo) / "docs" / "observations" / f"{observed['capture']['date']}-ko-KR-arrange-menus-census.json"
        if rc != 0 or not path.exists():
            return rc, ["record not written"], None
        canon_guard.check_record(str(path), found, set(), canon_guard.canon.load_manifest())
        return rc, found, json.load(open(path, encoding="utf-8"))

    rc, found, rec = guard_failures()
    case("a generated census record passes check-canon-citations", rc == 0 and not found, (rc, found[:3]))
    case("it cites the shipped string and proves the other absent",
         rec and [c["value"] for c in groups_.expand(rec)] == [shipped]
         and rec["canon_absent"][0]["strings"] == [absent_text], rec and (rec.get("canon_groups"), rec.get("canon_absent")))
    # MUTANT: drop the citation emission. The record must then be refused, or the case above proves nothing.
    rc, found, _ = guard_failures(lambda strings, loc, canon: ({}, [], []))
    case("MUTANT: a generator that emits no canon block is refused by the guard", rc == 0 and bool(found),
         (rc, found[:2]))

    # 9. Classification: regions before headers, so a region under a track-labelled area is a region.
    r = row("AXLayoutItem", "AXWindow[x]/AXGroup[트랙 콘텐츠]/AXLayoutArea[34개의 ‘Studio Grand’ 트랙]/AXLayoutItem", help="리전은 1 마디")
    case("region under a track-labelled area is a region", records.classify(r) == "arrange.regions", records.classify(r))
    r = row("AXSlider", "AXWindow[x]/AXGroup[컨트롤 막대]/AXGroup[재생헤드 위치]/AXSlider[마디]", description="마디")
    case("control bar routes to transport", records.classify(r) == "arrange.transport", records.classify(r))
    r = row("AXButton", "AXWindow[x]/AXGroup/AXList/AXGroup/AXButton", description="chrome")
    case("unlabelled chrome stays unclassified", records.classify(r) is None, records.classify(r))

    # 10. `evidence_scope`: the proposer reads the label's declaration of WHERE its evidence may
    #     come from, so a claim retracted as the wrong element is not re-proposed the next run.
    #     Measured 2026-09-06 (#793): `markerListDeleteMenuItem` means the Delete in the Marker
    #     List window; the menus census carries the Edit menu's Delete on the same role with the
    #     same string, and re-running the proposer for two unrelated labels put the retracted block
    #     back verbatim and flipped the locale to `measured`, reported as an improvement.
    menubar = [row("AXMenuItem", "AXMenuBar/AXMenuBarItem[편집]/AXMenu/AXMenuItem[삭제]", title="삭제")]
    window = [row("AXMenuItem", "AXWindow[마커 리스트]/AXMenuItem[삭제]", title="삭제")]

    def scoped_labels(scope, rows):
        json.dump(census(rows), open(cpath, "w"))
        doc = labels(markerListDeleteMenuItem=("Delete", ["삭제"]))
        if scope is not None:
            doc["labels"]["markerListDeleteMenuItem"]["evidence_scope"] = scope
        return propose.main(cpath, write(tmp, doc))[2]

    WINDOW = {"path_contains": "AXWindow[", "reason": "the Marker List is a window"}
    # The control first: without the declaration the menu-bar row IS proposed. A case that cannot
    # fail proves nothing, and this is the exact reading the fix has to keep refusing.
    case("unscoped, the menu bar's Delete is proposed for the Marker List label",
         "markerListDeleteMenuItem" in scoped_labels(None, menubar), "")
    case("scoped by path, the menu bar's Delete is refused",
         "markerListDeleteMenuItem" not in scoped_labels(WINDOW, menubar), "")
    case("the same scope still admits the reading taken in the window",
         "markerListDeleteMenuItem" in scoped_labels(WINDOW, window), "")
    case("scoped by surface, a row from another surface is refused",
         "markerListDeleteMenuItem" not in scoped_labels(
             {"surfaces": ["plugin.window"], "reason": "r"}, menubar), "")
    case("scoped by surface, a row from that surface is admitted",
         "markerListDeleteMenuItem" in scoped_labels(
             {"surfaces": ["arrange.menus"], "reason": "r"}, menubar), "")

    # 10b. A MALFORMED scope makes the proposer refuse, not shrug. It used to read the fields
    #     straight out of the object, so `evidence_scope: "AXWindow["` and `path_contains: 5` were
    #     silently ignored — a scope written wrongly permitted everything — and `surfaces: 5`
    #     crashed the tool. Named by review 2026-09-07. Refusing is the safe direction for a tool
    #     whose output is a citation; the guard is what reports WHY it is malformed.
    menubar = [row("AXMenuItem", "AXMenuBar/AXMenuBarItem[편집]/AXMenu/AXMenuItem[삭제]", title="삭제")]

    def with_scope(scope):
        json.dump(census(menubar), open(cpath, "w"))
        doc = labels(markerListDeleteMenuItem=("Delete", ["삭제"]))
        doc["labels"]["markerListDeleteMenuItem"]["evidence_scope"] = scope
        return propose.main(cpath, write(tmp, doc))[2]

    # `{"why": ...}` is in this list because a reason was checked by the truthiness of `str(...)`,
    # which a dict satisfies — so it reached the proposer through the same fail-closed call.
    for bad in ("AXWindow[", {"reason": "r", "path_contains": 5}, {"reason": "r", "surfaces": 5},
                {"reason": "r"}, {"path_contains": "AXMenuBar/"},
                {"surfaces": ["arrange.menus"], "reason": {"why": "the track rail"}}):
        try:
            props = with_scope(bad)
            crashed = None
        except Exception as exc:                                   # noqa: BLE001
            props, crashed = {}, repr(exc)
        case(f"a malformed scope {bad!r} refuses rather than permitting or crashing",
             crashed is None and "markerListDeleteMenuItem" not in props, crashed or props)

    # 10c. `--apply` must not write a guess over the ledger's declared `match`. Four labels disagree
    #      today, and a run that loosens `exact` to `contains` then matches under the rule it just
    #      installed — and the guard, reading the document, agrees with it.
    json.dump(census([row("AXMenuItem", "AXMenuBar/AXMenuBarItem[F]/AXMenu/AXMenuItem[x]",
                          title="자동화 확장")]), open(cpath, "w"))
    doc_exact = labels(fixtureAutomationContext=("automation", ["자동화"]))
    lp_m = write(tmp, doc_exact)
    _, _, props_m, _ = propose.main(cpath, lp_m)
    case("a label declaring `exact` is not matched by containment",
         "fixtureAutomationContext" not in props_m, props_m)
    json.dump(census([row("AXMenuItem", "AXMenuBar/AXMenuBarItem[F]/AXMenu/AXMenuItem[자동화]",
                          title="자동화")]), open(cpath, "w"))
    doc_m2 = labels(fixtureAutomationContext=("automation", ["자동화"]))
    # `roles` DECLARED, or `apply` skips this label before it reaches the line under test —
    # The synthetic label has no Swift consumer or role hint. Without declared roles this passed while the
    # mutation it exists to catch changed nothing, which is the failure mode round two named.
    doc_m2["labels"]["fixtureAutomationContext"]["roles"] = ["AXMenuItem"]
    lp_m2 = write(tmp, doc_m2)
    _, _, props_m2, _ = propose.main(cpath, lp_m2)
    assert props_m2.get("fixtureAutomationContext"), "the fixture must propose, or apply never runs"
    propose.apply(lp_m2, json.load(open(cpath)), props_m2,
                  {"arrange.menus": "2026-09-05-ko-KR-arrange-menus-census"})
    case("...and --apply leaves that declaration alone",
         json.load(open(lp_m2, encoding="utf-8"))["labels"]["fixtureAutomationContext"]["match"]
         == "exact",
         json.load(open(lp_m2, encoding="utf-8"))["labels"]["fixtureAutomationContext"].get("match"))

    # 10d. A label the Swift cannot speak about and the ledger does not declare has NO agreed mode.
    #      The guard refuses it outright, so a proposal made under a guess is one made under a rule
    #      nothing agreed to — and `apply` used to WRITE that guess, turning a guard-red ledger green
    #      by installing the rule that legitimised its own match. Round five, 2026-09-07.
    json.dump(census([row("AXMenuItem", "AXMenuBar/AXMenuBarItem[F]/AXMenu/AXMenuItem[x]",
                          title="자동화 확장")]), open(cpath, "w"))
    undeclared = labels(fixtureAutomationContext=("automation", ["자동화"]))
    undeclared["labels"]["fixtureAutomationContext"].pop("match")
    undeclared["labels"]["fixtureAutomationContext"]["roles"] = ["AXMenuItem"]
    lp_u = write(tmp, undeclared)
    _, _, props_u, _ = propose.main(cpath, lp_u)
    case("a label with no agreed match mode is not proposed at all",
         "fixtureAutomationContext" not in props_u, props_u)
    propose.apply(lp_u, json.load(open(cpath)), props_u, {})
    case("...and --apply does not install a guessed mode for it",
         "match" not in json.load(open(lp_u, encoding="utf-8"))["labels"]["fixtureAutomationContext"],
         json.load(open(lp_u, encoding="utf-8"))["labels"]["fixtureAutomationContext"])

    # 10e. A record is chosen by FILENAME, and nothing makes that name agree with its `host.locale`.
    #      Writing the census locale into a block citing a record measured elsewhere is a block the
    #      guard then refuses — written, and reported as success.
    obs_loc = Path(tempfile.mkdtemp())
    json.dump({"id": "2026-09-05-ko-KR-mislabelled-census", "date": "2026-09-05",
               "host": dict(HOST, locale="en-US"), "surface": "arrange.menus",
               "observations": [{"role": "AXMenuItem", "title": "내보내기"}]},
              open(obs_loc / "2026-09-05-ko-KR-mislabelled-census.json", "w", encoding="utf-8"),
              ensure_ascii=False)
    json.dump(census([row("AXMenuItem", "AXMenuBar/AXMenuBarItem[F]/AXMenu/AXMenuItem[내보내기]",
                          title="내보내기")]), open(cpath, "w"))
    lp_l = write(tmp, labels(exportMenuItem=("Export", ["내보내기"])))
    _, _, props_l, _ = propose.main(cpath, lp_l)
    saved_loc, propose._GUARD.OBS = propose._GUARD.OBS, str(obs_loc)
    try:
        n_l, _ = propose.apply(lp_l, json.load(open(cpath)), props_l,
                               {"arrange.menus": "2026-09-05-ko-KR-mislabelled-census"})
    finally:
        propose._GUARD.OBS = saved_loc
    case("a record measured in another locale is not cited, however it is named",
         n_l == 0 and not (json.load(open(lp_l, encoding="utf-8"))["labels"]["exportMenuItem"]
                           .get("provenance")), n_l)

    # 10f. `--apply` must honour a `coverage_paths[locale]` the document already carries. It is
    #      legal to hold one while the locale is `unmeasured` — the guard skips that state — so a
    #      run that validated without it wrote a `measured` the guard then refused.
    json.dump(census([row("AXButton", "AXWindow[Other]/AXButton[Solo]", title="솔로")]),
              open(cpath, "w"))
    obs_cp = Path(tempfile.mkdtemp())
    # The census row sits in a WINDOW, so its surface is `arrange.window` — mapping only
    # `arrange.menus` made `apply` skip this label before the line under test, and the case passed
    # while the mutation it exists to catch changed nothing.
    rid_cp = inline_record(obs_cp, json.load(open(cpath))["census"][0])
    doc_cp = labels(trackSoloButton=("솔로", []))
    doc_cp["labels"]["trackSoloButton"]["roles"] = ["AXButton"]
    doc_cp["labels"]["trackSoloButton"]["coverage_paths"] = {"ko-KR": "AXWindow[Target]"}
    lp_cp = write(tmp, doc_cp)
    _, _, props_cp, _ = propose.main(cpath, lp_cp)
    saved_cp, propose._GUARD.OBS = propose._GUARD.OBS, str(obs_cp)
    try:
        assert props_cp.get("trackSoloButton"), "the fixture must propose, or apply never runs"
        _, n_cov_cp = propose.apply(lp_cp, json.load(open(cpath)), props_cp,
                                    {"arrange.window": rid_cp})
    finally:
        propose._GUARD.OBS = saved_cp
    # A canonical that is ALSO listed as a variant takes the provenance branch, so the coverage
    # constraint must not be applied to it. `LabelSet` stores both without objecting.
    doc_both = labels(trackSoloButton=("솔로", ["솔로"]))
    doc_both["labels"]["trackSoloButton"]["roles"] = ["AXButton"]
    doc_both["labels"]["trackSoloButton"]["coverage_paths"] = {"ko-KR": "AXWindow[Target]"}
    lp_both = write(tmp, doc_both)
    _, _, props_both, _ = propose.main(cpath, lp_both)
    saved_b, propose._GUARD.OBS = propose._GUARD.OBS, str(obs_cp)
    try:
        n_prov_both, _ = propose.apply(lp_both, json.load(open(cpath)), props_both,
                                       {"arrange.window": rid_cp})
    finally:
        propose._GUARD.OBS = saved_b
    case("a canonical listed as a variant is not held to the coverage path",
         n_prov_both == 1, n_prov_both)

    case("a dormant coverage_paths is honoured when coverage is written",
         n_cov_cp == 0 and json.load(open(lp_cp, encoding="utf-8"))["labels"]["trackSoloButton"]
         ["coverage"]["ko-KR"] == "unmeasured", n_cov_cp)

    case("a well-formed scope still admits the row it allows",
         "markerListDeleteMenuItem" in with_scope(
             {"reason": "r", "surfaces": ["arrange.menus"]}), "")

    # 11. `locale-align.py`: a translation READ from two censuses of the same walk. What it must
    #     refuse is the point — an index alignment, the Apple menu, and any pair it cannot place.
    def mi(path, title):
        return row("AXMenuItem", path, title=title)

    def pair(base_rows, target_rows, label_sets, **entry_extra):
        doc = labels(**label_sets)
        for name in label_sets:
            doc["labels"][name].update(entry_extra)
        return align.candidates(census(base_rows, "en-US"), census(target_rows, "ja-JP"),
                                doc["labels"])

    case("skeleton drops the displayed title and keeps the structure",
         align.skeleton(mi("AXMenuBar/AXMenuBarItem[File]/AXMenu/AXMenuItem[Export]", "Export"))
         == align.skeleton(mi("AXMenuBar/AXMenuBarItem[ファイル]/AXMenu/AXMenuItem[書き出す]", "書き出す")),
         align.skeleton(mi("AXMenuBar/AXMenuBarItem[File]/AXMenu/AXMenuItem[Export]", "Export")))

    B = "AXMenuBar/AXMenuBarItem[F]/AXMenu/"
    base3 = [mi(B + "AXMenuItem[A]", "Bounce"), mi(B + "AXMenuItem[B]", "Export")]
    # An EXTRA row on the target side, ahead of the one we care about. Under index alignment
    # `Export` would be paired with `挿入` and the reading would be confidently wrong.
    target3 = [mi(B + "AXMenuItem[A]", "バウンス"), mi(B + "AXGroup/AXMenuItem[X]", "挿入"),
               mi(B + "AXMenuItem[B]", "書き出す")]
    # A second capture on the same build may be a different walk. Retain the
    # main menu for alignment and never pair two panels opened by different steps.
    holds = load("decision_inputs", "locale_holds.py")
    evidence = records._module("census_evidence")
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder)
        (root / "evidence").mkdir()
        english = dict(HOST, locale="en-US", process="a" * 64)
        release = {k: english[k] for k in ("version", "build")}

        def reference(day, kind, reading):
            surface = reading["surface"]
            suffix = "-navigated" if kind == "navigation" else ""
            rid = f"{day}-en-US-{surface.replace('.', '-')}{suffix}-census"
            rel = f"evidence/{day}-en-US-{kind}.census.jsonl"
            raw = dict(host=english, menu_bar=[], kind=kind, census=[reading])
            record = dict(id=rid, date=day, schema=3, host=english, surface=surface, evidence=[rel],
                          observations=records.observations(surface, [reading]))
            (root / rel).write_text(evidence.dumps(raw))
            (root / (rid + ".json")).write_text(json.dumps(record))

        reference("2026-11-17", "navigation-free", base3[-1])
        panel = row("AXButton", "AXWindow/AXButton", title="Export", surface="project.lifecycle", step="save_as")
        reference("2026-11-18", "navigation", panel)
        before = {}
        walks = holds.references(root, "ja-JP", release, before)["en-US"]
        case("menu and panel both reach role narrowing", {d["kind"] for d in walks} == {"navigation-free", "navigation"}, walks)
        base = census([item for walk in walks for item in walk["census"]], "en-US")
        target = census([dict(panel, step="import_midi_file", title="wrong"), target3[-1]], "ja-JP")
        found, _, _, stats = align.candidates(base, target, labels(exportMenuItem=("Export", []))["labels"],
                                              per_walk=True)
        case("an English panel cannot hide or impersonate the matching English menu",
             stats["pairs"] == 1 and found["exportMenuItem"]["target"] == "書き出す", (found, stats))
        original = {file.name for file in root.glob("*-census.json")}
        reference("2026-11-19", "navigation-free", dict(base3[-1], title="Replaced"))
        after = {}
        holds.references(root, "ja-JP", release, after, available=original)
        case("an English retry invalidates a dependent decision", holds.decision_digest({}, "ja-JP", release, before)
             != holds.decision_digest({}, "ja-JP", release, after), (before, after))

    props, amb, _cont, stats = pair(base3, target3, dict(exportMenuItem=("Export", [])))
    case("an inserted target row does not shift the pairing after it",
         (props.get("exportMenuItem") or {}).get("target") == "書き出す", (props, stats))
    case("the unplaceable row is counted, not approximated",
         stats["unplaced_target"] == 1 and stats["unplaced_base"] == 0, stats)

    # The Apple menu carries the SYSTEM locale. On a host whose system language never changed both
    # censuses show the same string there, so a pair taken from it reads as "not translated".
    apple = "AXMenuBar/AXMenuBarItem[Apple]/AXMenu/"
    props, _, _cont, stats = pair([mi(apple + "AXMenuItem[S]", "Bounce")],
                           [mi(apple + "AXMenuItem[S]", "バウンス")],
                           dict(bounceMenuItem=("Bounce", [])))
    case("Apple-menu rows are excluded from the alignment",
         "bounceMenuItem" not in props and stats["system_owned"] == 1, (props, stats))

    # Two aligned rows carrying the canonical whose targets DISAGREE. Choosing one would write a
    # real record, the right role and the right attribute about the wrong element — #793's shape.
    props, amb, _cont, _ = pair([mi(B + "AXMenuItem[A]", "Delete"), mi(B + "AXMenuItem[B]", "Delete")],
                              [mi(B + "AXMenuItem[A]", "削除"), mi(B + "AXMenuItem[B]", "消去")],
                         dict(exportMenuItem=("Delete", [])))
    case("disagreeing targets are reported, never resolved",
         "exportMenuItem" not in props and set(amb.get("exportMenuItem") or {}) == {"削除", "消去"},
         (props, amb))

    # ...but two aligned rows AGREEING is not ambiguity, it is corroboration.
    props, amb, _cont, _ = pair([mi(B + "AXMenuItem[A]", "Delete"), mi(B + "AXMenuItem[B]", "Delete")],
                              [mi(B + "AXMenuItem[A]", "削除"), mi(B + "AXMenuItem[B]", "削除")],
                         dict(exportMenuItem=("Delete", [])))
    case("agreeing targets are one candidate, not a conflict",
         (props.get("exportMenuItem") or {}).get("target") == "削除", (props, amb))

    props, _, _c, _ = pair([mi(B + "AXMenuItem[A]", "Bounce")], [mi(B + "AXMenuItem[A]", "Bounce")],
                       dict(bounceMenuItem=("Bounce", [])))
    case("an untranslated string is not a candidate", "bounceMenuItem" not in props, props)

    # The base row must BE the canonical, not merely contain it. An aligned pair returns the whole
    # target string, so a containment match hands back the translation of the CONTAINING string —
    # `region` matched inside `cycle region` gives `サイクルリージョン`, which is a different label.
    # Two of the first 18 candidates this tool produced were this shape.
    props, _, cont, _ = pair([row("AXLayoutItem", "AXWindow[x]/AXLayoutItem[cycle region]",
                                  description="cycle region")],
                             [row("AXLayoutItem", "AXWindow[x]/AXLayoutItem[サイクルリージョン]",
                                  description="サイクルリージョン")],
                             dict(regionHelpKeyword=("region", [])))
    case("a containment-only match is refused, not proposed",
         "regionHelpKeyword" not in props, props)
    case("...and is reported with what it actually saw",
         (cont.get("regionHelpKeyword") or [{}])[0].get("target") == "サイクルリージョン", cont)

    props, _, _c, _ = pair([mi(B + "AXMenuItem[A]", "Bounce")], [mi(B + "AXMenuItem[A]", "バウンス")],
                       dict(bounceMenuItem=("Bounce", ["バウンス"])))
    case("a variant already declared is not re-proposed", "bounceMenuItem" not in props, props)

    props, _, _c, _ = pair([row("AXMenuBarItem", "AXMenuBar/AXMenuBarItem[Bounce]", title="Bounce")],
                       [row("AXMenuBarItem", "AXMenuBar/AXMenuBarItem[バウンス]", title="バウンス")],
                       dict(bounceMenuItem=("Bounce", [])))
    case("the base row's role must fit the label's shape", "bounceMenuItem" not in props, props)

    # The label's `evidence_scope` gates the BASE row too: a label that may only be read in a
    # window may not learn its translation from the menu bar either.
    props, _, _c, _ = pair([mi(B + "AXMenuItem[A]", "Delete")], [mi(B + "AXMenuItem[A]", "削除")],
                       dict(markerListDeleteMenuItem=("Delete", [])),
                       evidence_scope={"path_contains": "AXWindow[", "reason": "r"})
    case("a scoped label does not learn its translation from outside its scope",
         "markerListDeleteMenuItem" not in props, props)

    # And every candidate says whether anything narrower than a role admitted it.
    props, _, _c, _ = pair([mi(B + "AXMenuItem[A]", "Bounce")], [mi(B + "AXMenuItem[A]", "バウンス")],
                       dict(bounceMenuItem=("Bounce", [])))
    case("an unscoped candidate is marked as resting on its role alone",
         props["bounceMenuItem"]["scoped"] is False, props)
    props, _, _c, _ = pair([mi(B + "AXMenuItem[A]", "Bounce")], [mi(B + "AXMenuItem[A]", "バウンス")],
                       dict(bounceMenuItem=("Bounce", [])),
                       evidence_scope={"surfaces": ["arrange.menus"], "reason": "r"})
    case("a scoped candidate says so", props["bounceMenuItem"]["scoped"] is True, props)

    # Both ends must identify the named control even if the structural paths align.
    panel = dict(stemExportDismissButton=("Cancel", []))
    scope = {"surfaces": ["project.export"], "path_contains": "AXButton{CancelButton}",
             "attribute": "title", "reason": "The export panel's Cancel title"}
    cancel = row("AXButton", "AXWindow/AXButton{CancelButton}", surface="project.export", title="Cancel")
    translated = dict(cancel, title="キャンセル")
    props, _, _, _ = pair([cancel], [dict(translated, surface="project.lifecycle")], panel, roles=["AXButton"],
                          evidence_scope={"surfaces": ["project.export"], "reason": "Only within export"})
    case("a surface-only scope also binds the translation", not props, props)
    for reason, base_row, target_row, wanted in (
            ("same panel and attribute", cancel, translated, True),
            ("target from a different panel", cancel, dict(translated, surface="project.lifecycle"), False),
            ("two descriptions instead of titles", dict(cancel, title=None, description="Cancel"),
             dict(translated, title=None, description="キャンセル"), False)):
        props, _, _, _ = pair([base_row], [target_row], panel, roles=["AXButton"], evidence_scope=scope)
        case("alignment checks both observations: " + reason,
             (props.get("stemExportDismissButton") or {}).get("target") == ("キャンセル" if wanted else None), props)

    if failures:
        for f in failures: print(f"FAIL {f}")
        return 1
    print(f"{ran[0]} case(s) pass: the proposer matches the way the product matches, gates on role, "
          f"and cites only records that exist")
    return 0


if __name__ == "__main__":
    sys.exit(main())
