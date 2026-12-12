# Roadmap

[**v3.20.3**](https://github.com/MongLong0214/logic-pro-mcp/releases/tag/v3.20.3) is the latest stable release, published on 8 December 2026 from [`fdef48e`](https://github.com/MongLong0214/logic-pro-mcp/commit/fdef48e18b730cc217ac4e1aa8039f85b7368ddb).

[Changes since the tag](https://github.com/MongLong0214/logic-pro-mcp/compare/v3.20.3...4e38b34b072ca291b8d0f577115c82d4d0d16f7e) and open work as of 12 December 2026, 07:21 UTC.

This roadmap supersedes [#308](https://github.com/MongLong0214/logic-pro-mcp/issues/308) as the project index for design decisions and open work.
See the [architecture decision records](../adr/README.md) for design history and the linked issues for acceptance criteria.

## Next verification

**13 December 2026** is the planned verification date for Logic Pro 13.0.1, subject to availability and the current queue clearing. Check the installed build against the [reference data](../canon/README.md), repeat the [ten-locale campaign](../locale/CAMPAIGN-RUNBOOK.md), refresh the UI atlas and run native qualification.

- **Capture the right screen** ([#1746](https://github.com/MongLong0214/logic-pro-mcp/issues/1746)). Verify the app, window and controls before accepting a reading or closing a dialog.
- **Preserve earlier evidence** ([#1747](https://github.com/MongLong0214/logic-pro-mcp/issues/1747)). Keep repeated captures distinct and protect unrelated edits if a campaign stops.
- **Expand live qualification** ([#1697](https://github.com/MongLong0214/logic-pro-mcp/issues/1697)). On Logic Pro 13.0 (7801), 17 of [146 registered operations](../../Tests/LogicProMCPTests/QualificationLiveGateVerdictTests.swift) have live coverage. The [remaining 129](../qualification/NOT_QUALIFIED_ON_LOGIC13.md) each have a recorded reason. Check both the write and its restoration independently.

## Open pull requests

Queued PRs carry the [merge-ready label](https://github.com/MongLong0214/logic-pro-mcp/pulls?q=is%3Apr+is%3Aopen+label%3Amerge-ready).

| Status | Work |
| --- | --- |
| Queued | [#1738](https://github.com/MongLong0214/logic-pro-mcp/pull/1738) checks bar limits for navigation and MIDI files. |
| Queued | [#1739](https://github.com/MongLong0214/logic-pro-mcp/pull/1739) adds verified plug-in removal for a specific slot. |
| Queued | [#1740](https://github.com/MongLong0214/logic-pro-mcp/pull/1740) previews track renames, colors and moves without applying them. |
| Queued | [#1741](https://github.com/MongLong0214/logic-pro-mcp/pull/1741) tries the control surface before a foreground metronome shortcut. |
| Queued | [#1742](https://github.com/MongLong0214/logic-pro-mcp/pull/1742) reads Tape Delay and Overdrive parameters. |
| Queued | [#1744](https://github.com/MongLong0214/logic-pro-mcp/pull/1744) checks the requested PCM format against the exported file header. |
| Queued | [#1745](https://github.com/MongLong0214/logic-pro-mcp/pull/1745) closes the editor opened by a failed parameter read. |
| Open | [#1759](https://github.com/MongLong0214/logic-pro-mcp/pull/1759) compares each bar of a candidate recording with a fixed mix and stems. |
| Draft, on hold | [#1761](https://github.com/MongLong0214/logic-pro-mcp/pull/1761) would reuse native results on eligible retries. It still rejects some valid retries. |

## Suno stems to editable MIDI

[#1749](https://github.com/MongLong0214/logic-pro-mcp/issues/1749) aims to preserve editable notes and verify the sound of every part after reopening.

1. Define per-bar comparisons ([#1750](https://github.com/MongLong0214/logic-pro-mcp/issues/1750)) and capture the instrumental reference, stems and MIDI from the same revision ([#1751](https://github.com/MongLong0214/logic-pro-mcp/issues/1751)).
2. Align the score and tempo map ([#1752](https://github.com/MongLong0214/logic-pro-mcp/issues/1752)), fit reusable Sampler instruments ([#1753](https://github.com/MongLong0214/logic-pro-mcp/issues/1753)) and verify the self-contained project after reopening ([#1754](https://github.com/MongLong0214/logic-pro-mcp/issues/1754)).
3. Compare the mix, individual parts and muted versions ([#1755](https://github.com/MongLong0214/logic-pro-mcp/issues/1755)). Refine the score and sounds against those comparisons ([#1756](https://github.com/MongLong0214/logic-pro-mcp/issues/1756)) while preserving direct edits across revisions ([#1757](https://github.com/MongLong0214/logic-pro-mcp/issues/1757)).

## Selected changes merged since v3.20.3

- **Clients and tools.** Release metadata ([#1684](https://github.com/MongLong0214/logic-pro-mcp/pull/1684)), idle process handling ([#1685](https://github.com/MongLong0214/logic-pro-mcp/pull/1685)), tool annotations ([#1699](https://github.com/MongLong0214/logic-pro-mcp/pull/1699)), Linux catalog listing ([#1701](https://github.com/MongLong0214/logic-pro-mcp/pull/1701)) and desktop packaging ([#1702](https://github.com/MongLong0214/logic-pro-mcp/pull/1702)).
- **Editing.** Plug-in bypass ([#1709](https://github.com/MongLong0214/logic-pro-mcp/pull/1709)), dialog inspection and response ([#1710](https://github.com/MongLong0214/logic-pro-mcp/pull/1710)), input monitoring ([#1711](https://github.com/MongLong0214/logic-pro-mcp/pull/1711)), region renaming ([#1732](https://github.com/MongLong0214/logic-pro-mcp/pull/1732)), track stacks ([#1734](https://github.com/MongLong0214/logic-pro-mcp/pull/1734)) and faster fader lookup ([#1737](https://github.com/MongLong0214/logic-pro-mcp/pull/1737)).
- **Verification.** Window settling ([#1743](https://github.com/MongLong0214/logic-pro-mcp/pull/1743)), checks against the captured locale data ([#1748](https://github.com/MongLong0214/logic-pro-mcp/pull/1748)), notification handling ([#1758](https://github.com/MongLong0214/logic-pro-mcp/pull/1758)) and paired macOS test shards ([#1760](https://github.com/MongLong0214/logic-pro-mcp/pull/1760)).

## Other open issues

| Area | Remaining work |
| --- | --- |
| Clients | Check directory indexing after the Linux listing change ([#1690](https://github.com/MongLong0214/logic-pro-mcp/issues/1690)), retest desktop permissions ([#1655](https://github.com/MongLong0214/logic-pro-mcp/issues/1655)) and gather Creator Studio evidence ([#1546](https://github.com/MongLong0214/logic-pro-mcp/issues/1546)). |
| Tracks | Finish input monitoring checks ([#1693](https://github.com/MongLong0214/logic-pro-mcp/issues/1693)), verify color readback ([#970](https://github.com/MongLong0214/logic-pro-mcp/issues/970)), preserve stack membership when sorting ([#969](https://github.com/MongLong0214/logic-pro-mcp/issues/969)) and extend the organization preview to execution ([#1688](https://github.com/MongLong0214/logic-pro-mcp/issues/1688)). |
| Mixer and plug-ins | Reduce fader latency ([#1606](https://github.com/MongLong0214/logic-pro-mcp/issues/1606)), complete insert chains ([#1618](https://github.com/MongLong0214/logic-pro-mcp/issues/1618)), extend parameter reads ([#1430](https://github.com/MongLong0214/logic-pro-mcp/issues/1430)), snapshots and batch edits ([#955](https://github.com/MongLong0214/logic-pro-mcp/issues/955)), Compressor settings ([#299](https://github.com/MongLong0214/logic-pro-mcp/issues/299)) and third-party controls ([#306](https://github.com/MongLong0214/logic-pro-mcp/issues/306)). |
| Routing | Verify strip identity ([#862](https://github.com/MongLong0214/logic-pro-mcp/issues/862)), bus and aux creation ([#967](https://github.com/MongLong0214/logic-pro-mcp/issues/967)), individual routing changes ([#291](https://github.com/MongLong0214/logic-pro-mcp/issues/291)) and complete project repairs ([#971](https://github.com/MongLong0214/logic-pro-mcp/issues/971)). |
| MIDI and transport | Finish input contracts ([#1692](https://github.com/MongLong0214/logic-pro-mcp/issues/1692)) and background commands ([#1516](https://github.com/MongLong0214/logic-pro-mcp/issues/1516)). Bind note reads to their target ([#302](https://github.com/MongLong0214/logic-pro-mcp/issues/302)) before transforming notes ([#303](https://github.com/MongLong0214/logic-pro-mcp/issues/303)). |
| Editing and export | Chord Track writes ([#1588](https://github.com/MongLong0214/logic-pro-mcp/issues/1588)), tempo maps ([#304](https://github.com/MongLong0214/logic-pro-mcp/issues/304)), Flex Pitch ([#305](https://github.com/MongLong0214/logic-pro-mcp/issues/305)), automation points ([#884](https://github.com/MongLong0214/logic-pro-mcp/issues/884)), relative automation trim ([#1723](https://github.com/MongLong0214/logic-pro-mcp/issues/1723)) and PCM export ([#1695](https://github.com/MongLong0214/logic-pro-mcp/issues/1695)). |
| Evidence and releases | Verify the same release artifact ([#284](https://github.com/MongLong0214/logic-pro-mcp/issues/284)), publish retrievable evidence ([#816](https://github.com/MongLong0214/logic-pro-mcp/issues/816)), compare labels across locales ([#1028](https://github.com/MongLong0214/logic-pro-mcp/issues/1028)), automate recovery ([#1403](https://github.com/MongLong0214/logic-pro-mcp/issues/1403)), require live acceptance ([#1586](https://github.com/MongLong0214/logic-pro-mcp/issues/1586)) and establish track focus before qualification ([#1605](https://github.com/MongLong0214/logic-pro-mcp/issues/1605)). |
