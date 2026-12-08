# Roadmap — source of truth

**This file records what is open, what each open issue needs to be resolved at the root, and the
order to work in.** The ADR programme's scheduling entry is [#308](https://github.com/MongLong0214/logic-pro-mcp/issues/308)
(START HERE), and each owning issue's body is that work's acceptance contract. Where this file and
an issue disagree, the issue is right.

The 2026-11-23 text (fourteen phases, twelve batches, hour forecasts, per-issue classification) is
replaced, not appended: main moved 136 commits since v3.19.0 and most of its rows were out of date.
Git has it (`git show 2eacb5d6:docs/roadmap/README.md`).

**Update rule.** Update this file in the pull request that changes an issue's delivery state. The
roadmap is a dated readback, not a CI policy surface. It measures nothing: Logic behaviour quoted
below comes from the linked issues and from `docs/qualification/not-qualified-logic13.json`.

## Shipped in 3.20.0 and 3.20.1

v3.20.1 (2026-11-30) is the published stable on Homebrew, the MCP registry and GitHub. It supersedes
3.20.0 (2026-11-29), which was published on GitHub only.

- **Closed 2026-11-28 to 2026-11-30:** #1598, #1600, #1601, #1603, #1604, #1621 (fixed, shipped in
  3.20.0); #1550, #1552, #1585 (fixed in 3.19.0, the reporter's Logic 13 evidence stands, a Logic 12.4
  or macOS 27 rerun cannot be made here); #1596 (not planned: Claude Desktop is not a supported
  client) and #1626 (not planned: the reporter's retest traced the refusals to a stale 3.18.0 server).
- **Shipped, open for a remainder or the reporter:** #1553 (List view: 6 of 8 runs wrote the file; the
  two failures were `stem_export_press_effect_not_observed` soon after opening the project), #1565
  (#1622 released; reporters asked to retest on 3.20.1), #1602 (alert refusal named; other write
  families not audited), #1606 (`set_volume` about 90 ms; direct write and batch open), #1618 (step 3,
  send to a bus, done and re-checked in 3.20.1 by #1659 and #1661; steps 1, 2 and 4 open).

## State — read 2026-11-30 at `main` `5fd1d31a`

```
34 open issues · 0 other open pull requests (#1662, release pipeline, merged 2026-11-30) · published stable v3.20.1 (2026-11-30) · source 3.20.1
```

**Qualification on Logic 13.0 (7801):** the v3.20.1 release qualification reported 24 in-scope
operations passed, 5 protocol smoke, 103 out of scope, 6 environmental preconditions, 0 failed, of 138.
`docs/qualification/not-qualified-logic13.json` lists each operation not live-qualified with its reason.

**Release:** `Scripts/release-pipeline.sh vX.Y.Z` (#1662, merged 2026-11-30) runs the whole release as resumable
stages: cut, merge, candidate, qualify and tag, publish, Formula and registry, docs, site. 3.20.1 was
still released by hand; the next release is the pipeline's first real run.

### What one fix costs here (measured 2026-11-30)

The cost of closing an issue is set by these, not by writing code:

- **Pull request to merge:** the four merges of 2026-11-30 (#1661, #1664, #1665, #1663) took about 65 to
  105 min from the merge train's start. Waiting for a hosted runner was 20 to 40 min of that; the test
  build is about 30 min, native about 11 min, the four test shards about 15 to 25 min.
- **A red shard costs a whole cycle.** #1665 failed once on a literal the change made stale
  (`VersionConsistencyTests`), and the rerun cost another 65 min.
- **Local build on the loaded host:** 14 to 37 min for `swift build --build-tests` (2248 s on
  2026-11-30). A worker that builds twice spends an hour building.
- **One Logic session at a time.** Workers, native runs and the release qualification take
  `~/.hermes/cache/logic-cto/logic.lock` in turn. A live measurement is minutes; a release qualification
  about 8 min.
- **Independent review:** up to three automatic rounds per pull request, each 30 to 60 min.
- **One bounded worker at a time** (the jev-gate hook refuses a second until the first reports).

### What can and cannot be measured here

The host runs Logic Pro 13.0 (7801) on macOS 26.3; other locales are measured by switching. It cannot
run Logic 12.x, Creator Studio or macOS 27, so reports from those cannot be reproduced locally. They
are answered from the reporter's data and re-measured on 13.0 wherever the code path is shared, and
none is closed as unreproducible. Standing rules: every implementation gets tight live proof on real
Logic, ten locales are the default scope, one Logic session at a time, nothing is closed as impossible.

## How to finish all 34 fastest

With the costs above, the pull-request cycle, not Logic time and not coding, is the limit: roughly
seven merges a day if nothing goes red. Speed therefore comes from fewer cycles, each carrying more
fixes, and from never spending a cycle on something that fails offline.

1. **One pull request per shared root, not per issue.** The 2026-11-28 batches (#1647: #1601 and #1553;
   #1649: #1552, #1602 and #1606) closed five issues in two cycles. Group by the code a fix touches:
   track writes (#1599, #1605), mixer and send (#1606, #1618 steps 1 and 2, #1571), plug-in reads
   (#1417, #1430, #299), export (#1553), dialogs (#1602).
2. **Run the shard filter locally before pushing.** Build once, then `swift test --skip-build
   --no-parallel --filter` with the suites the change touches plus `VersionConsistency|Issue425|OperationCatalog`.
   The red shard on #1665 would have been caught in about 3 min.
3. **Measure several issues in one Logic session.** A batch's live before/after runs back to back
   under one lock, on one fixture copy, against one origin/main build and one candidate build.
4. **Keep the offline lane busy while the live lane is held.** Unit tests from measured values, code
   reading and the next batch's analysis need no Logic and run while a native run or qualification
   holds the lock.
5. **One review per batch, fix only blockers.** Findings that are not critical are recorded in the
   pull request and do not start another round.
6. **Release after each wave with the pipeline**, so reporters can confirm on Homebrew. Issues
   waiting on a reporter get one comment naming the release and the exact check, then are closed with
   their evidence when the check passes or after 7 days of silence, never as impossible.
7. **Programmes are sliced.** #284, #291, #302 to #306, #955, #967, #969, #971 and #1028 each advance by
   their next proved slice; "resolved at the root" for them is the issue body's acceptance, which
   takes many cycles. They start only when the defect waves are empty.

## Next 10

1. **#1599** — Rename by index and by `target_ref` on Logic 13; #1600 (select) is fixed, so this is the
   rename write itself. In progress.
2. **#1553** — List view: find why two of eight runs end `stem_export_press_effect_not_observed`
   right after the project opens. In progress.
3. **#1602** — Audit every write family for the blocking-dialog check; batch with #1605 (focus) as
   "state before a write".
4. **#1618** — Steps 1, 2 and 4 of the vocal chain on a fresh project, en and ko then eight locales.
5. **#1606** — Direct fader write or one-readback batch; measure write, readback and actor wait apart.
6. **#668** — `refresh_cache` on a project with 74 AX-visible rows.
7. **#1417** — Twenty first reads of mono Gain and Sample Delay after server start; batch with #1430.
8. **#1430** — ChromaVerb, Space Designer, Tape Delay, Stereo Delay and Overdrive read-only parameters.
9. **#1571** — Pan mode and spread in `logic://mixer`.
10. **#1565** — Close with the reporters' 3.20.1 retest, or reopen work on what it shows.

## Plan to resolve all 34

Sizes: **S** hours, **M** about a day, **L** several days, **XL** a programme of its own. "Resolved at
the root" is the end state the owning issue's body would accept, not that a pull request merged. No row
closes an issue; the owner closes each one after the evidence it names exists. Logic time, not code,
orders the waves, since there is one session at a time; Wave 0 needs almost none and runs beside Wave 1.

### Wave 0 — Waiting on a reporter's retest (1)

| issue | resolved at the root means | first step | depends on | size |
|---|---|---|---|---|
| #1565 | On Logic 13 en-US no read hangs for the rest of the process after two reads, and a timeout after a write is State B unknown outcome naming the cause (Browser open, Logic off the current Space, saturated main thread). On main in #1622, which only refs the issue. | Ask jasonwallis777 and ryanhellerud1 to repeat their read-only probes on a build of main, not 3.19.0. Ours: reads 3 and 10 succeed after two hung reads, with the Browser open and with Logic off-Space, in en-US. | reporters; one en-US session | M |

### Wave 1 — Defects users hit on Logic 13 now (6)

#1599 and #1605 are both "the track write acts on the right row with the right focus"; #1602 and #1605
are both "the state before a write". Batch them.

| issue | resolved at the root means | first step | depends on | size |
|---|---|---|---|---|
| #1599 (closed) | Rename works by index and by `target_ref` with the name read back; State B never carries `success: true` with `isError: true` when the name did not change. | Measure the rename write on Logic 13 now that #1600 (select) is fixed; RED test from the measured values. | none (#1600 closed) | M |
| #1553 (closed) | `export_run` stem works with the Export panel in List and Column view on Logic 13. 3.20.0 selects the List-view row (6 of 8 runs wrote the file; two runs soon after opening the project ended `stem_export_press_effect_not_observed`; Logic 12.4 not run). Before it, component selection required an `AXGroup`/`AXList` ancestor and refuses `stem_destination_component_group_unresolved`. | Add the List branch to `selectListedComponent` (`ProjectStemExportPanelDriver.swift`) through `AXTextField > AXCell > AXRow > AXOutline`, built from the reporter's two ancestor chains as fake-AX tests, keeping Column and every refusal; one live List and Column comparison. | live Logic, one run | M |
| #1602 | Every write family handles an open blocking dialog alike; the System Overload alert is its own named error; mixer writes refuse while it is open (they report State A today). | Offline: list write operations without the pre-write blocking-dialog check. Then provoke the alert on the host (small buffer, heavy instruments) and read its role and text to name it. | live Logic to provoke it | M |
| #1605 | The native preflight sets Tracks-list focus itself or says what to do, or is shown not to need it. Observation only; no reproduction without the demo's outside automation. | Reproduce: click the arrange area and rename tracks as the demo did, then run the preflight. If it reproduces, the preflight is CI-owned; hand it to the CTO. | live Logic; #1604 same family | S |
| #1618 | On a fresh project an agent builds EQ → DeEsser 2 → Compressor → Pitch Correction plus a ChromaVerb send, every step State A, checked in en and ko and then the other eight locales. Step 3 is done in 3.20.0 (send to a bus with `allow_create_aux`, Bus 1 only, the Aux is never removed); steps 1, 2 and 4 are open. | Run the chain to see which of steps 1, 2 and 4 (does `set_param_verified` stop at visible slots) fail; reuse an existing aux first, creation waits for #967. | #967 for creating a bus; live Logic | M |
| #668 (closed) | `refresh_cache` completes inside its deadline with all four sections on a project with about 74 AX-visible rows. #1566 took a 165-track tutorial from 24.6 s then a timeout to 7.7 to 11.7 s, but that fixture exposes only 11 rows. | Open a copy of the preserved project whose metadata says 74 tracks, count the AX-visible rows (expand track stacks), run refresh repeatedly. | live Logic, one run | S |

### Wave 2 — Requested features, each starting with one measurement (9)

The recall-sheet reporter's four requests (#1417, #1430, #1571, and the read half of #884) share one
read-only path and are worth planning as one.

| issue | resolved at the root means | first step | depends on | size |
|---|---|---|---|---|
| #1606 | Fader writes are bounded by Logic, not by stepping: a direct value write or a batch with one readback, still verified. In 3.20.0 `set_volume` takes about 90 ms (was about 530 ms) and the track toggles about 0.33 to 0.41 s; the direct-write and batch questions remain. | Timed run of 15 writes on the host that splits write, readback and actor wait (the demo's log was never saved); try a direct value write and the MCU fader against the detent route. One pass also times #1601 and #1600. | #1565's actor wait if the split shows it | M |
| #1588 | Region rename by track and region with the name read back; Chord Track write at bar and beat with read back, or the published measurement of why not. Reporter is on Logic 12.2; only 13.0 can be measured. | Region rename first (builds on region selection and track rename); census the Chord Track as a global track in parallel. | #1600 (selection); live Logic | L |
| #1417 | On Logic 13 mono Gain and Sample Delay read State A (#1424 added `phase_invert` and `delay`) and no first read after server start leaves its editor open. | Twenty first reads after server start on Logic 13, recording AXSubrole, the close-button read status and window presence, the capture asked on 2026-10-25. | live Logic; the 12.4 case cannot be run | S |
| #1430 | `get_param_verified` answers State A for the recall-sheet parameters of ChromaVerb, Space Designer, Tape Delay, Stereo Delay and Overdrive in ten locales. | Build the fixture with #1619's insert (the missing fixture no longer blocks), then dump each editor's AX tree read-only. | #1619 merged; live Logic | L |
| #299 | Every Compressor parameter reads and writes verified (threshold, `limiter_on` and `auto_release` exist). Substance overlaps #1430, #1417 and #955: one reader family. | One more parameter, ratio first, through the existing Controls-view writer. | live Logic | L |
| #1571 | `logic://mixer` reports pan mode (balance or Stereo Pan) and the spread where the tree has it, `null` with a reason where it does not. | Read-only dump of the pan knob's AXHelp and AXDescription in each mode on Logic 13; refresh the canon index for the "stereo pan" string first. | canon index; live Logic | M |
| #884 | Automation is readable per track (which parameters carry data), then volume points by position and value, then add, set and delete a point with a read back. Today only the current-playhead value is readable. | Finite measurement on Logic 13 of the sources that could hold points: the lane's parameter popup, the Event List (shared with #302), the saved project. Ship the which-parameters read first. | #302's Event List walk; live Logic | L |
| #1516 | Operations run with Logic in the background through verified MIDI key-command bindings; one qualified region command. The catalog, binding inspection and `toggle_metronome` slice are merged (#1522, #1562). | Measure whether Key Commands is reachable through Accessibility on Logic 13 (the 2026-11-23 state said it is not); the answer picks Learn through the owned MIDI port or another binding route. | live Logic 13 | L |
| #1546 | Creator Studio verified by someone who has it: attestation from `--qualify --variant creator` on a disposable project, then fixes for what it shows. The source comment that calls the variant permanently out of scope should be reworded. | Answer the reporter with the exact commands and a draft-pull-request path; check whether a #1600 reporter's "Creator Studio 13.0 (7801)" is the build number our host reports. | the reporter's Creator Studio host; macOS 27 | L |

### Wave 3 — Evidence and verifier programme (6)

#284, #1028, #1586 and #1403 are one programme seen from four sides: #1586 restates #1028 for the
current verifier, #1403 asks the same of the unattended path, and #816 is the publication half of #284.

| issue | resolved at the root means | first step | depends on | size |
|---|---|---|---|---|
| #284 | The release candidate's exact bytes pass live qualification on en-US and ko-KR (core profile), the evidence is bound to those bytes, and a release cannot publish without it. 17 of 138 operations qualify today. | Make every Wave 1 fix land with its recipe so it leaves the 121 list; then the 69 `unknown_param_probe_only` by user value. | live Logic; #1590 (version-tagged cells, merged) | XL |
| #1028 | Acceptance rows as data per ticket, a fixed verifier that judges from Apple's data, and the label census in ten locales. #1590 measured ko-KR; when filed, 2 of 65 harnesses ran all ten locales. | Census the next locale (en-US) with the #1590 tool; review the outside verifier example posted 2026-11-15 as input, as the owner asked. | live Logic, one locale a session | XL |
| #1586 | A feature counts as done only when its acceptance row ran on real Logic with an independent readback and restore. This is #1028's scope; the one unique item is the caller gap: a connected caller's `inspect_session` omitted Solo, Mute and Record values and returned no strip links. | Read current main's `inspect_session` on Logic 13 for Solo, Mute, Record Enable and verified strip links; report the result on the thread. | #1028 | M |
| #816 | The qualified release's evidence is retrievable and hash-bound to the executable, with the actual guarantee of an unsigned release written down (integrity yes, authenticity no). | Write that reconciliation with #284 first; then publish the evidence file with its hash beside `SHA256SUMS.txt`. | #284 | M |
| #1403 | No step from merge through native qualification to release needs a person. The 2026-11 CI fixes (handshake, cancel, native-only rerun) are slices of it. | Check the body's remaining items against the pipeline as it runs today and mark those #1576 and #1463 made moot; the rest go to the CTO. | CTO-owned CI | M |
| #308 | The permanent index. Its top block is r5 of 2026-09-22 and points at a queue that has moved. | After this file merges, replace the top block with a pointer here. | this pull request | S |

### Wave 4 — Session repair and organization (6)

Each needs Logic 13 re-measurement first; their last measurements predate it. #971 integrates
the others, so it goes last.

| issue | resolved at the root means | first step | depends on | size |
|---|---|---|---|---|
| #291 | Exact bus, output and send repairs verified, with restore, across the ten locales. Send-level and the Korean/English Send-only completions are qualified; the last measured failure (2026-10-29) was `compensationFailed` after 600 s on Output → Bus 1. | Re-run that Output → Bus 1 compensation on Logic 13. | live Logic; #967 for bus creation | XL |
| #967 | Create or reuse the intended bus and aux without disturbing routing, and delete only what we created. Blocker measured: the original Mixer strip objects retire during creation, so ownership cannot rest on object identity. | Re-acquire the created strip by name and channel after creation, and test that on Logic 13. | #291 | XL |
| #969 | Verified sorting, exact ordering, grouping and view layout that do not break Track Stacks. Mixer visibility is shipped (#1142, #1143, #1521); ordering, grouping and layout are not. | Exact-order primitive on Logic 13 once select works; the second #1600 reporter's stack case is the test. | #1600; live Logic | XL |
| #862 | An MCU strip index binds to a Logic channel, so a plug-in edit through MCU names its target. Logic re-banks on selection and nothing reads the bank offset; banking settle is fixed (250 ms). | Route search: read the strip's name from the device after each bank and compare it with the intended channel; measure whether it identifies one channel. | live Logic with MCU bound | L |
| #970 | A verified read of a track's colour, then writes. Provider searches so far (the floating Color window, the Inspector, Track Color Bars, the saved project) found no readable colour. | Repeat the attribute sweep on Logic 13; then test an independent read of the exact header's colour bar by screen sampling at the header's AX frame. | live Logic | L |
| #971 | One approved multi-domain repair runs end to end with an independent final readback. Reuses the audit, Saga and #1519 slice; nothing is rebuilt. | Pure adapter and coordination tests over the slices that already exist. | #291, #967, #969, #970 | XL |

### Wave 5 — Provider backlog (6)

Each is a programme; its first slice is one real thing proved on Logic 13, then expansion.

| issue | resolved at the root means | first step | depends on | size |
|---|---|---|---|---|
| #302 | A production, target-bound, complete note read of the selected region, then an independent comparison. A partial Event-List read is merged (#1480). As measured 2026-09-09 the release binary carries no expected-source seam, so a positive match is structurally impossible. | Move the independent expected source from the debug-only seam into production. | live Logic | XL |
| #303 | One exactly selected note's velocity changes and restores with a full independent read. | Read-only plan once #302's snapshot is valid. | #302 | L |
| #304 | The Tempo List is read target-bound (a reader exists), then one event's BPM edit, then Smart Tempo. | Expose the Tempo List snapshot with complete or partial semantics; #1621's Beats pause can use it. | live Logic | XL |
| #305 | A Flex-analysed monophonic audio region is inspected with stable note identity, then one scalar edit. No producer exists. | Prepare one disposable project holding an analysed audio region by hand, then census the audio editor. | live Logic; fixture | XL |
| #306 | One exact third-party plug-in build, insert and parameter reads and writes two-way; then generalise. | Pick the plug-in a user workflow names; the Controls-view read path already worked once. | #862, #299 | XL |
| #955 | A parameter snapshot and diff of what has verified reads, then a batch with a proven inverse. Activate only for a named workflow. | A snapshot composed from the existing reads (Channel EQ, Compressor threshold, Gain, Noise Gate, Sample Delay). | #299, #1430, #1417 | XL |

## Overlaps, and what we cannot finish alone

- **One fix, several issues:** #1599 and #1605 (track write on the right row and focus); #1602 and #1605
  (state before a write); #1606 and #1618 steps 1 and 2 (mixer and send writes); #1586 restates #1028,
  #1403 overlaps it, #816 is half of #284; #299, #1417, #1430 and #955 share one reader family; #971
  integrates #291, #967, #969 and #970; #303 waits on #302; #1618's bus step overlaps #967.
- **Needs an answer or a platform we do not have:** #1565 (reporters retest on 3.20.1), #1546 (needs a
  Creator Studio host; the reporter has offered). The host cannot run Logic 12.x or macOS 27.
- **Whole programmes, not a single fix:** #284, #1028, #291, #967, #969, #971, #302 to #306, #955. Each
  row names the one slice to prove next.
- **No issue yet, carried from 2026-11-23 and not re-measured:** `create_marker` does not apply its name
  on Logic 13; Key Commands is not exposed to Accessibility on Logic 13.

## What this file does not claim

It does not turn a merged pull request into a resolved issue, or a native pass into whole-issue
completion. Issue state here is a transcription of GitHub at the date above.
