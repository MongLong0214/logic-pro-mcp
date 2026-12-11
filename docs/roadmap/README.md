# Roadmap — source of truth

**This file records what is open and the order to work in.** Each owning issue's body is that work's
acceptance contract; where this file and an issue disagree, the issue is right. #308 points here.

The 2026-11-30 text (waves, sizes, measured cycle costs) is replaced, not appended. Git has it
(`git show fdef48e1:docs/roadmap/README.md`).

**Update rule.** Update this file in the pull request that changes an issue's delivery state. The
roadmap is a dated readback, not a CI policy surface. It measures nothing: Logic behaviour quoted
below comes from the linked issues and from `docs/qualification/not-qualified-logic13.json`.

## Principles

- **All 10 locales from the first PR** (de, en, es, fr, it, ja, ko, pt-BR, zh-Hans, zh-Hant),
  mechanically: labels come from `ui-labels.json`, each cell tagged with the Logic build it was
  measured on, and identity uses locale-independent identifiers. "en now, others later" is not done.
- **An operation is supported only when live-qualified** on real Logic with an independent readback.
  Declared and implemented is not supported.
- **Workers run in parallel; only live Logic steps are serialized**, on the one Logic session, by
  `~/.hermes/cache/logic-cto/logic.lock`.

## State — read 2026-12-08 at `main` `fdef48e1`

```
45 open issues · 2 open pull requests (#1684, #1685) · published stable v3.20.3 (2026-12-08) · source 3.20.3
```

**Qualification on Logic 13.0 (7801):** 17 of 140 operations qualified live; 123 are listed in
`docs/qualification/not-qualified-logic13.json` with their reason (#1697).

## Shipped in 3.20.2 and 3.20.3

- **v3.20.2 (2026-12-01):** every UI write refuses while a blocking Logic dialog is open (#1602);
  `insert_plugin` fills a fourth Audio FX slot (#1618); stem export through the volume root in List
  view (#1553); `logic://transport/state` reports `read_timing` and Logic's CPU, so the #1565 timeout is
  measurable, not fixed.
- **v3.20.3 (2026-12-08):** #1677 (the Control Bar census and Mixer area search no longer walk table
  rows; with the Browser open a transport read went from a 26.7 s timeout to 0.22–0.71 s, #1565), #1679
  (the server exits when its client goes away) and #1680 (mute and solo key commands work under
  non-ASCII input sources such as 2-Set Korean). Each entry names the Logic version it was tested on.
  The metadata PR #1684 (Formula, `server.json`, README) is open.

## Work order

### Track A — release hygiene (serial)

1. **#1684** — merge the 3.20.3 metadata.
2. **#1685** — fixes #1683: an idle server spawned `osascript`/`ps`/`pgrep` every 3 s while Logic was
   closed, leaking WindowServer ports; it now detects Logic in-process and does not poll while Logic is
   closed. Open.
3. **3.20.4** with #1683, through `Scripts/release-pipeline.sh`.

### Track B — parallel, no Logic needed

- **#1689** — `title` and the four behaviour hints on every tool, derived from the per-command metadata.
  Local branch `fix/feat-1689`, uncommitted.
- **#1690** — Linux listing build for directory indexing; every call refuses with "needs macOS and Logic
  Pro". Local branch `fix/feat-1690`, uncommitted.
- **#1692** — MIDI and transport input contracts (chord size, zero duration, signed pitch bend,
  continuous wind, ...), tested against a MIDI receiver sink.
- **Claude Desktop support** — now a supported client (Isaac, 2026-12-08), reversing #1655 and #1596.
  Ships an `.mcpb` bundle signed with a project-owned self-signed code-signing certificate, so
  permission grants survive upgrades; no Apple Developer Program. Local branch
  `feat/claude-desktop-support`, uncommitted.

### Track C — live, serialized on the one Logic by `logic.lock`

1. **#1606** — `set_volume` latency: direct write or one-readback batch. Local branch `fix/perf-1606`,
   uncommitted.
2. **#668** — `refresh_cache` within its deadline on a project with 74 AX-visible tracks. Local branch
   `fix/perf-668`, no changes yet.
3. **#1686** — track colour: measure independent colour readback first (AX, saved project, other paths
   without new TCC); without one, `set_color` ships as State B. Settles #970.
4. **#1687** — track stacks: create, flatten, add and remove members, with exact member readback.
5. **#1688** — one-call organize with a dry run, on the existing inspect → plan → Saga flow. Depends on
   #1686, #1687 and #969–#971.
6. Also live: **#1693** input monitoring, **#1694** bypass by exact slot, **#1695** PCM bounce/export
   contract, **#1696** read and answer the open dialog.

### Track D — continuous

- **#1697** — qualify the 121 unqualified operations in all 10 locales, most-used areas first: tracks,
  mixer, transport, navigate. Progress is the entry count in `not-qualified-logic13.json`.

## External reports, open for the reporter or a retest

- **#1565** — 3.20.2 `read_timing` located the reporter's stall in the Control Bar census (2026-12-02);
  3.20.3 fixes that walk; waiting on the reporter's retest.
- **#1678** — open; 3.20.3 entries now name the Logic version each change was tested on; waiting on the
  reporter.
- **#1417** — editor-cleanup settlement merged in #1518 (2026-11-02); the Logic 12.4 mono case cannot be
  run here.
- **#1430** — a fixture source was found (2026-10-28); no parameter read is claimed yet.
- **#1516** — catalog, binding inspection and `toggle_metronome` merged; reporter acknowledged
  (2026-11-22).
- **#1546** — Creator Studio needs the reporter's host; invited to lead with evidence (2026-11-05).
- **#1571** — read-only Logic 13 measurement posted (2026-11-12); pan mode is not yet reported.
- **#1588** — plan posted (2026-11-17): region rename first, then Chord Track.
- **#884** — Event List measured read-only on Logic 12.3 (2026-10-30); no automation-point read yet.

## Design umbrellas — open as contracts for unimplemented features

- **#284** — release enforcement of same-artifact live qualification.
- **#291** — exact bus, output and send repairs verified with restore in ten locales.
- **#299** — the remaining Compressor parameters, verified.
- **#302** — production, target-bound MIDI note readback.
- **#303** — MIDI note transforms (after #302).
- **#304** — Tempo List edits and Smart Tempo.
- **#305** — Flex Pitch on an analysed region.
- **#306** — one exact third-party plug-in, two-way.
- **#308** — the ADR programme index.
- **#816** — retrievable, hash-bound qualification evidence.
- **#862** — binding an MCU strip index to a Logic channel.
- **#955** — parameter snapshots, diff and batch with inverse.
- **#967** — create or reuse a bus/aux without disturbing routing.
- **#969** — stack-safe sorting, ordering, grouping and layout.
- **#970** — verified track colour readback (see #1686).
- **#971** — end-to-end approved session repair.
- **#1028** — fixed verifier judging from Apple's data in ten locales.
- **#1403** — no human-dependent step from merge to release.
- **#1586** — completion tied to live acceptance; `inspect_session` caller gap.
- **#1602** — the System Overload alert as its own named error (the blocking-dialog refusal shipped in
  3.20.2).
- **#1605** — native preflight setting Tracks-list focus itself.
- **#1618** — vocal-chain steps 1, 2 and 4 on a fresh project.

## What this file does not claim

It does not turn a merged pull request into a resolved issue. Issue and branch state here is a
transcription of GitHub and this host at the date above.
