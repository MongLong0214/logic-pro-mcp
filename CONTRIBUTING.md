# Contributing to Logic Pro MCP

## Quick start for contributors

Found a bug? [Open an issue](https://github.com/MongLong0214/logic-pro-mcp/issues/new/choose). Want to fix it? [Open a pull request](https://github.com/MongLong0214/logic-pro-mcp/compare).

1. Fork the repo and make your change on a branch.
2. Run the tests for what you touched (for example `swift test --filter <YourTest>`, or `python3 Scripts/test_<name>.py`).
3. Open a pull request and fill in the template. Say what you ran and what you could not.
4. Maintainers run the full CI and the Logic live E2E, then merge. Fork PRs cannot run the live E2E themselves, so maintainers run it before merging; you do not need Logic for that.
5. If your change states no fact about Logic (docs, tests, CLI text), keep this line in the PR body: `This pull request body states no fact about Logic: <your reason>` ([details](docs/canon/README.md#if-you-are-opening-an-issue-or-a-pull-request)).

Thanks for your interest. Logic Pro MCP is a Swift 6 actor-based macOS binary that bridges Logic Pro to the Model Context Protocol.

You do not need a full Logic Pro setup for many contributions. Docs, examples, issue reproduction notes, parser tests, validation tests, and CLI message improvements can usually be completed with Swift and the normal unit test suite.

Start here:

- Review the [open issues](https://github.com/MongLong0214/logic-pro-mcp/issues?q=is%3Aissue%20is%3Aopen) and choose a narrow, already-scoped change.
- Comment on the issue before starting if the issue has ambiguity about scope or acceptance criteria.
- Keep each PR narrow. One issue, one behavioral change, one verification story.

## Who does what

**You do not need to run every repository-wide check locally before opening a pull request.**
Run the checks that are relevant to your change, and write down in the description exactly what you
ran, what it printed, and what you could not verify. "I did not run this, and here is why" is a
usable answer; presenting something unverified as verified is not.

| | |
|---|---|
| **You** | the change, the tests that cover it, the evidence you can actually produce, and an honest list of what you could not |
| **CI** | the full applicable regression suite, the coverage floors, and every repository guard — before anything merges |
| **Authorized automation** | applicable live Logic verification, bounded recovery, independent review, merge, and explicit unsuccessful termination when a required capability remains unavailable |

Do not turn missing verification into a request for somebody to click, log in, grant access, attest a
result, retry, or merge. Record the missing evidence and its reason. The authorized workflow either
collects it through its existing noninteractive host and credentials, recovers within its finite
budget, or terminates unsuccessfully with the gap preserved. A draft may describe incomplete work,
but it is not a human-action queue.

### Local evidence, by kind of change

| Change | What to prepare locally | Who finally verifies it |
|---|---|---|
| Ordinary Markdown and examples | `git diff --check`; a factual claim still needs whatever evidence backs it | normal CI and review — no blanket Logic install requirement |
| Package or build declarations | the relevant build, `swift package describe` for a product change, and a consumer smoke build where one applies | the existing full regression suite and guards, in CI |
| Narrow parser or validation behaviour | the targeted test and a relevant build | CI regression and coverage |
| Shared state, routing or safety | focused evidence; the full local suite when that is feasible for you | CI, plus focused review of the evidence |
| Logic-facing readback or write | focused tests and whatever observation you can make — say so if you have no live access | the authorized native-verification workflow, with explicit failure if its required host or capability remains unavailable |
| CI or workflow changes | the guard and condition tests for what you touched, and any lint you can run | how the checks actually behave on a representative Actions run, plus existing CI |

A small contribution is meant to stay small. [#944](https://github.com/MongLong0214/logic-pro-mcp/issues/944)
is the shape: a product declaration, the documentation around it, `swift package describe`, and a
build from a consumer package are the relevant local evidence for it. A full local regression run is
not a precondition for submitting that.

## Citing Logic's own data

A change that states a fact about Logic cites Logic. `docs/canon/README.md` is the design; this is
what you need to do.

**You do not need Logic installed for most of it.** The corpus is committed under `docs/canon/`, so
these work anywhere:

```
Scripts/logic_canon.py resolve <ref>              # what value does this reference name?
Scripts/logic_canon.py check '<ref>=<value>'      # does this quote hold?
Scripts/logic_canon.py absent <source> <locale> '<string>'   # prove a string is not in the corpus
Scripts/check-canon-citations.py                  # the gate CI runs
```

**You do need Logic to pin a key nobody has cited yet.** `resolve` reads the committed index, and
only `Scripts/logic_canon.py build` on a machine with Logic can add to it. If you need a key that
is not there, say so in the pull request. The authorized workflow must acquire it noninteractively
or terminate with that evidence gap; do not request a manual pin and do not work around it by
quoting a value the index cannot check.

**If your change states nothing about Logic**, write the sentence `docs/canon/README.md` gives
under *The opt-out*, with the reason. A protocol-only change may say this truthfully even when it
edits a path classified as Logic-facing: directory membership scopes source/evidence bindings but
is not itself a native observation. Quoted Apple values still require citations, and the declaration
does not replace the live evidence required to accept a native behavior change.

**If your change rests on what Logic does rather than a string it ships**, name the
`canon_not_applicable` record it adds under `docs/observations/`; the conditions are in
`docs/canon/README.md` under *If you are opening an issue or a pull request*.


## Prerequisites

- macOS 14+
- Swift 6.0+ from Command Line Tools
- Logic Pro — latest release prioritized (the release `AXLocalePolicy.currentLogicVersion` declares), works down to the 12.0.1 floor best-effort (only for live E2E testing — unit tests run without it). Live-verify against the newest Logic Pro version you have; that is the first-class target.

## Low-Risk PRs

Low-risk PRs are intentionally narrow and reviewable:

- Documentation examples in `README.md`, `docs/SETUP.md`, `docs/API.md`, or `docs/TROUBLESHOOTING.md`
- New unit tests around validation, JSON envelopes, parser edge cases, permission summaries, or resource schemas
- Clearer CLI or error output that does not change the public contract
- Reproduction notes for an existing issue, especially with exact Logic Pro/macOS versions
- Small refactors that remove duplication without changing routing, safety, or fallback behavior

Avoid these unless the issue explicitly asks for them:

- New automation fallbacks
- Logic-facing write behavior
- Release, Homebrew, or installer trust changes
- Broad rewrites across multiple channel/router surfaces
- Claims that something is "verified" without independent readback evidence

## Development Loop

```bash
git clone https://github.com/MongLong0214/logic-pro-mcp.git
cd logic-pro-mcp

swift build              # debug
swift test               # the unit and integration suite on the current source tree
swift build -c release   # release binary at .build/release/LogicProMCP
```

The suite is large and grows with every change, so this guide does not quote a test count — one
written down here is wrong by the following week, and a number nobody re-measures is the kind of
claim this project asks contributors not to make. `swift test 2>&1 | tail -5` reports what the
current tree actually ran.

For a faster local iteration:

```bash
# After making changes to source + tests:
swift test --filter <testName>
```

Use `swift test --no-parallel` before asking for review when the change touches shared routing, state, resource envelopes, or safety-sensitive behavior.

## Live E2E Testing

With Logic Pro launched and the MCP server registered, run the live test script:

```bash
Scripts/live-e2e-test.py
# Strict live release-tree attestation:
LOGIC_PRO_MCP_STRICT_LIVE=1 Scripts/live-e2e-test.sh
```

This exercises every tool against a real Logic Pro instance. Requires:
- Logic Pro 12+ running with a blank project
- MCU Control Surface registered (see [docs/SETUP.md](docs/SETUP.md))
- Accessibility + Automation permissions granted

Live E2E is not required for docs-only PRs or unit-test-only PRs. If an issue requires live evidence, include the exact command, Logic Pro version, macOS version, and the observed State A/B/C result in the PR description.

## Project Layout

```
Sources/LogicProMCP/
├── Channels/          7 native channels (MCU, AX, AppleScript, CoreMIDI, CGEvent, MIDIKeyCmds, Scripter)
├── Dispatchers/       10 MCP tool handlers (Transport, Tracks, Mixer, Plugins, MIDI, Edit, Navigate, Project, Audio, System)
├── MIDI/              Protocol layer (MCU, MMC, SMF, NoteSequenceParser)
├── Accessibility/     AX helpers (AXHelpers, AXLogicProElements, AXValueExtractors)
├── State/             StateCache actor + StatePoller + models
├── Resources/         MCP resource handlers
├── Server/            LogicProServer + ServerConfig
└── Utilities/         DestructivePolicy, AppleScriptSafety, Logger, PermissionChecker

Tests/LogicProMCPTests/  the Swift test target
Scripts/                 install / uninstall / live E2E / Scripter JS
docs/                    public setup, API, troubleshooting, README media, and public issue PRDs/tickets
artifacts/               generated local artifacts; only explicitly published fixtures belong in git
```

## Documentation Policy

Keep `docs/` intentionally public-facing. Default end-user docs are `SETUP.md`, `API.md`, and `TROUBLESHOOTING.md`; README media is limited to the demo GIF/MP4 plus the registry/social thumbnail. Planned work has two places: the [roadmap](docs/roadmap/README.md) says what comes and in which order, and the body of each issue says how it is built and accepted. There are no ticket or PRD files. Release detail belongs in `CHANGELOG.md` or GitHub Releases, maintainer process belongs in `CONTRIBUTING.md`, and architecture summaries belong in README/API unless they become too large.

Do not commit internal PRDs, private ticket boards, spike notes, private reviews, session handoffs, local workspace paths, personal identifiers, chat transcripts, or community-user provenance.

## Channel Priority

When adding a new operation, assign it to the channel with the best protocol support:

| Priority | Channel | Use for |
|----------|---------|---------|
| 1 | **CoreMIDI** | Any operation that has a documented MIDI protocol (MMC locate, virtual port send, Scripter CC) |
| 2 | **AppleScript** | Project lifecycle (`open`, `close`, `save`). Logic's scripting dictionary is narrow but stable for these. |
| 3 | **MCU** | Master volume (`set_master_volume`) and mixer state feedback. 14-bit, bidirectional. No fallback. Fader/pan writes now route to Accessibility (since #83); `set_send` is not exposed. |
| 4 | **MIDIKeyCommands** | Edit menu shortcuts (undo, quantize, split, etc.) via virtual MIDI CC. |
| 5 | **Scripter** | Plugin parameter control via a user-installed JS insert. |
| 6 | **Accessibility** | Last-resort UI queries (track enumeration, marker reading, region probing). |
| 7 | **CGEvent** | Avoid — synthetic keyboard events. Only used as ultimate fallback. |

Register the operation in `ChannelRouter.v2RoutingTable` as an ordered list; the router tries each channel in turn.

When adding or changing routes, do not add quiet fallback chains. If a fallback is necessary, make the condition, reason, and verification boundary visible in the response or logs.

## Branch and PR Workflow

1. Create a branch from current `main`.
2. Link exactly one issue unless the issue explicitly groups related work.
3. Add or update tests before changing production behavior.
4. Keep generated media, local Logic projects, and temporary artifacts out of the PR.
5. Open a PR with the template filled in, including exact commands run.
6. Do not push directly to `main`.

Use this branch naming style:

```bash
git switch -c docs/setup-cursor-example
git switch -c test/note-sequence-parser-invalid-channel
git switch -c fix/permission-summary-automation-copy
```

## Before you ask for review

The local-evidence table above is the whole pre-submission obligation. What follows is not a list
of commands to run before submitting — it is what a change of a particular kind still needs before
it can be merged, and most of it is owned by CI or the authorized automation.

- New behaviour is covered by at least one test.
- CI holds the coverage floors (`region >= 70%`, `line >= 78%`). You do not have to measure them
  locally; a high-risk Logic-facing change aims at roughly 90% line coverage on the surface it
  touches, or explains what live evidence stands in for direct measurement.
- Public API change → a `CHANGELOG.md` entry under `[Unreleased]`; a new MCP tool also needs README
  and `docs/API.md`.
- New dependency → say why, in the description.
- Security-sensitive change → update `SECURITY.md`.
- Logic-facing write or readback change → update `docs/API.md`, `docs/TROUBLESHOOTING.md` and
  `CHANGELOG.md` when the public behaviour or the live evidence changes.
- A `CHANGELOG.md` entry that changes how the server drives Logic ends by naming the Logic versions
  (with build) and locales it ran on, and says "Logic 12.4 not run" when 12.4 was not run (#1678).
  An entry that does not touch Logic says "Does not drive Logic".
- Release version change → leave published install URLs pinned to the existing stable tag until a
  real release exists. Publishing bumps `ServerConfig`, the manifest, the Formula, the installer
  default, the tests, README, SETUP, API and CHANGELOG together through the authorized release
  workflow.

If a gate is one you cannot run, say so in the description and say why. Do not mark unverified live
behaviour as verified, and do not request a person to supply the missing result. The automated path
must produce the evidence, recover within its budget, or finish unsuccessfully with the gap intact.

## Releasing

Run the full command suite in English to verify effects, refusals and restoration on the release build.
In each of the ten languages, open the same disposable fixture with an audio insert and a send, then run
`Scripts/livekit/locale_census.py --binary B --out DIR --locale L` to record the controls Logic exposes.
Repeat the widest language with a narrow window in a separate directory to identify which toolbars fold (#2026).
Run `LOCALE_DUMPS=DIR LOCALE_LOGIC_VERSION=VERSION LOCALE_LOGIC_BUILD=BUILD swift test -j 4 --filter LocaleReplayTests` and
`Scripts/locale_compare.py DIR/*.json --narrow NARROW/L.json --history` to check the readers, structure,
unique label matches, formatted values and detection of past failures offline.
Keep live checks in every language for macOS open and save panels, plug-in commands and any lookup or
historical failure the comparison cannot verify, retaining full runs until the replacement passes.


One command runs the whole release, from a clean checkout of `main`:

```bash
Scripts/release-pipeline.sh vX.Y.Z [--from STAGE] [--until STAGE] [--dry-run]
```

Stages, in order: `preflight`, `cut`, `land`, `candidate`, `qualify-and-tag`, `publish-verify`,
`metadata`, `registry`, `issues`, `docs`, `site`, `verify`. Each stage reads the world (git refs, the GitHub API,
files on `origin/main`, the public site and registry) to decide whether it is already done, and ends
with one line, `RESULT stage=<name> status=<done|skipped|held|failed> detail=<short>`. The exit is
non-zero on `failed` (1) and `held` (3).

- **Resume.** Run the same command again, or name the stage with `--from`. Finished stages answer
  `skipped`. `--dry-run` does every read and local computation and pushes, opens, dispatches, tags,
  merges and deploys nothing. `land` takes the cut pull request from `release/vX.Y.Z`; `--pr N` names another.
- **Issues.** The milestone named `X.Y.Z` is the list of the issues that the release closes. `preflight` refuses a
  version without that milestone, and one whose change log names an open issue that is in no milestone. After
  publication the `issues` stage posts `$LPM_WORK_DIR/lpm-release-X.Y.Z/answers/<number>.md` in each open issue of the
  milestone, closes it, and fails while one is left. `verify` looks again.
- **Cut.** Moves `## [Unreleased]` into `## [X.Y.Z] — date` (refusing an empty one, and leaving the
  placeholder line `Issue425ContractTests` needs), bumps every file that pins the previous version (not a Swift `//` comment that names it as history, and not
  `publishedVersion == "X"` in `VersionConsistencyTests.swift`, which the metadata stage moves after publication),
  runs the build, the serial tests of every file that reads CHANGELOG/README/version/docs, and the CI doc
  checks, then opens the pull request. Explanatory prose (a "supersedes" line, a known-limit that was fixed) is not
  generated; commit it to the release branch before `land`.
- **Land.** Native qualification runs on this Mac. Set `LPM_QUAL_FIXTURE` (the `.logicx` to copy),
  `LPM_FOCUS_BIN` (the program that focuses Logic) and `LPM_LIVE_LOCK` (the live lock every job that drives
  Logic takes). It is retried once, and only for Logic not being
  frontmost or a GitHub 5xx, never for a test failure (a failed test wins over any retryable cause). A
  finished run is rerun with `--failed` only, and an exact CI run that already succeeded is reused. If the PR
  head or `main` moves while native runs, qualification restarts (at most twice). Preparation and
  qualification hold the live lock; if another job holds it the stage stops with `logic-busy`, and if
  `LPM_LIVE_LOCK` is unset with `live-lock-unset`. Each preparation
  copies the fixture into a new directory, `$LPM_FIXTURE_DIR/fx-release-pipeline-<random>.logicx`, and records
  its device, inode and a token written inside it in `$LPM_FIXTURE_DIR/fx-release-pipeline.json`. The runner
  closes (by AppleScript document reference, `saving no`) or removes only the directory that record proves, so a
  held release resumes with its copy still open. Anything else, a replacement at the same path included, stops
  preparation with `foreign-logic-document-open` and nothing is closed or removed. Before each focus attempt the
  copy must still be the front document (`fixture-not-front-document`) and the recorded directory
  (`fixture-copy-changed`); a refused close stops with `logic-close-unsupported`, and an unreadable record with
  `fixture-record-unreadable`, again with nothing closed or removed.
- **Hold.** To stop the release before any tag exists (for example while a review is open), write the
  reason on one line in `.release-hold` at the repo root, or set `RELEASE_HOLD=<reason>` in CI. The file is
  deliberately untracked (it is git-ignored and local to the release host); `RELEASE_HOLD` is the CI form.
  `release.sh` qualifies, then checks the hold, then tags, all in one invocation, so a hold ends the stage
  with `status=held` and the reason. Remove the hold and re-run `--from qualify-and-tag`: that runs
  `release.sh` again and qualifies again (about 15 minutes); no earlier result is reused to tag. A hold
  present at `preflight` also stops there; run `--from cut --until candidate` to continue the earlier stages.
- **README.** "What changed in X.Y.Z" is generated from the CHANGELOG section (`python3
  Scripts/release_notes.py write`); `Scripts/check-readme-release-notes.py` fails CI when they disagree.
- **Signing.** The candidate job signs the binary with `Scripts/release-sign.sh` when the repository
  secrets `LPM_CODESIGN_P12` (base64 of the project certificate's `.p12`) and
  `LPM_CODESIGN_P12_PASSWORD` exist, and checks that the designated requirement names
  `Scripts/codesign-cert.pem`. Without them the binary is ad-hoc signed and `RELEASE-METADATA.json` says
  `adhoc`. Never replace the certificate: a new one changes the designated requirement and every user
  must grant permissions again. The `.mcpb` file itself is not `mcpb sign`ed: with this certificate `mcpb verify` still reports it unsigned.
- **Claude Desktop bundle.** `release-package.sh` builds `LogicProMCP.mcpb` (`Scripts/build_mcpb.py`, tool
  list read from the binary) and lists it in `SHA256SUMS.txt`; the `metadata` stage writes it into
  `server.json` `packages` with its sha256.
- **Site.** The landing site (`logic-pro-mcp-site`) pins its version in `product-facts.ts`, in claim-ledger
  `sourceRef`s, in per-tag evidence files and in prose, so the `site` stage writes its facts file and
  stops with `site-needs-manual-structure` until the site reads `app/content/release-facts.json`.

## Security Reports

Do **not** open a public issue for vulnerabilities. See [SECURITY.md](SECURITY.md) for the private disclosure process.

## Questions

For real-time help, coordination, and contributor chat, join the official Logic Pro MCP Discord: [https://discord.gg/4M3s79DBzz](https://discord.gg/4M3s79DBzz).

For anything that should stay searchable, open a GitHub Discussion or Issue with the `question` label.
