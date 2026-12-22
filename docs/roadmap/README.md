# Roadmap

[**v3.21.0**](https://github.com/MongLong0214/logic-pro-mcp/releases/tag/v3.21.0) is the latest stable release, published on 14 December 2026 from [`0825cf2`](https://github.com/MongLong0214/logic-pro-mcp/commit/0825cf209e01df1ec84f2589741342e7500ab4cf). It is on Homebrew, the MCP registry and GitHub.

Open work as of 14 December 2026.

This roadmap supersedes [#308](https://github.com/MongLong0214/logic-pro-mcp/issues/308) as the project index for design decisions and open work.
See the [architecture decision records](../adr/README.md) for design history and the linked issues for acceptance criteria.

## In v3.21.0

The full list is in the [CHANGELOG](../../CHANGELOG.md#3210--2026-12-14).

- **Claude Desktop.** Supported as a client. Each release carries the one-click `LogicProMCP.mcpb` bundle, release binaries are signed with the project certificate under a fixed identifier, and `--request-permissions` shows the macOS prompts ([#1655](https://github.com/MongLong0214/logic-pro-mcp/issues/1655)).
- **New verified operations.** Track stacks ([#1687](https://github.com/MongLong0214/logic-pro-mcp/issues/1687)), input monitoring ([#1693](https://github.com/MongLong0214/logic-pro-mcp/issues/1693)), region rename ([#1588](https://github.com/MongLong0214/logic-pro-mcp/issues/1588)), plug-in removal ([#1618](https://github.com/MongLong0214/logic-pro-mcp/issues/1618)), exact-insert bypass ([#1694](https://github.com/MongLong0214/logic-pro-mcp/issues/1694)), dialog read and answer ([#1696](https://github.com/MongLong0214/logic-pro-mcp/issues/1696)) and PCM bounce with header readback ([#1695](https://github.com/MongLong0214/logic-pro-mcp/issues/1695)).
- **Input contracts.** Chords of 1–128 notes, 0 ms notes, signed pitch bend, continuous wind, `goto_bar` to bar 43201 and track names through 511 UTF-8 bytes in all ten locales ([#1692](https://github.com/MongLong0214/logic-pro-mcp/issues/1692)).
- **Plug-in reads.** Tape Delay, Overdrive, ChromaVerb, Space Designer, Stereo Delay and Compressor Mix ([#1430](https://github.com/MongLong0214/logic-pro-mcp/issues/1430), [#299](https://github.com/MongLong0214/logic-pro-mcp/issues/299)).
- **Speed.** `set_volume` reuses header reads and waits on the fader's own readback ([#1606](https://github.com/MongLong0214/logic-pro-mcp/issues/1606)).

## Next verification

Logic Pro 13.0 (build 7801) is the measured version. When the test host updates to 13.0.1, check the installed build against the [reference data](../canon/README.md), repeat the [ten-locale campaign](../locale/CAMPAIGN-RUNBOOK.md), refresh the UI atlas and run native qualification.

- **Capture the right screen** ([#1746](https://github.com/MongLong0214/logic-pro-mcp/issues/1746)). Verify the app, window and controls before accepting a reading or closing a dialog.
- **Expand live qualification** ([#1697](https://github.com/MongLong0214/logic-pro-mcp/issues/1697)). On Logic Pro 13.0 (7801), 19 of 152 registered operations have live coverage. The [remaining 133](../qualification/NOT_QUALIFIED_ON_LOGIC13.md) each have a recorded reason. Check both the write and its restoration independently.

## Open pull requests

| Status | Work |
| --- | --- |
| On hold | [#1740](https://github.com/MongLong0214/logic-pro-mcp/pull/1740) previews track renames, colors and moves without applying them. |
| On hold | [#1788](https://github.com/MongLong0214/logic-pro-mcp/pull/1788) verifies MIDI edits after reopening a synthetic project. Select All times out after the reopen. |
| On hold | [#1848](https://github.com/MongLong0214/logic-pro-mcp/pull/1848) guards metronome MIDI Learn with consent and exact row readback. |

## Refine exported MIDI against audio stems

[#1749](https://github.com/MongLong0214/logic-pro-mcp/issues/1749) aims to preserve editable notes and verify the sound of every part after reopening.

1. Per-bar comparisons ([#1750](https://github.com/MongLong0214/logic-pro-mcp/issues/1750)) and the instrumental reference, stems and MIDI from one revision ([#1751](https://github.com/MongLong0214/logic-pro-mcp/issues/1751)) are done.
2. Align the score and tempo map ([#1752](https://github.com/MongLong0214/logic-pro-mcp/issues/1752)) and verify the self-contained project after reopening ([#1754](https://github.com/MongLong0214/logic-pro-mcp/issues/1754)). Reusable Sampler instruments ([#1753](https://github.com/MongLong0214/logic-pro-mcp/issues/1753)) are done.
3. Compare the mix, individual parts and muted versions ([#1755](https://github.com/MongLong0214/logic-pro-mcp/issues/1755)). Refine the score and sounds against those comparisons ([#1756](https://github.com/MongLong0214/logic-pro-mcp/issues/1756)) while preserving direct edits across revisions ([#1757](https://github.com/MongLong0214/logic-pro-mcp/issues/1757)).

## Other open issues

| Area | Remaining work |
| --- | --- |
| Clients | Check directory indexing after the Linux listing change ([#1690](https://github.com/MongLong0214/logic-pro-mcp/issues/1690)), confirm desktop permissions with the reporter ([#1655](https://github.com/MongLong0214/logic-pro-mcp/issues/1655)) and gather Creator Studio evidence ([#1546](https://github.com/MongLong0214/logic-pro-mcp/issues/1546)). |
| Tracks | Verify color readback ([#970](https://github.com/MongLong0214/logic-pro-mcp/issues/970)), preserve stack membership when sorting ([#969](https://github.com/MongLong0214/logic-pro-mcp/issues/969)) and extend the organization preview to execution ([#1688](https://github.com/MongLong0214/logic-pro-mcp/issues/1688)). |
| Mixer and plug-ins | Complete insert chains with a send to a bus ([#1618](https://github.com/MongLong0214/logic-pro-mcp/issues/1618)), extend parameter reads ([#1430](https://github.com/MongLong0214/logic-pro-mcp/issues/1430)), snapshots and batch edits ([#955](https://github.com/MongLong0214/logic-pro-mcp/issues/955)), Compressor settings ([#299](https://github.com/MongLong0214/logic-pro-mcp/issues/299)) and third-party controls ([#306](https://github.com/MongLong0214/logic-pro-mcp/issues/306)). |
| Routing | Verify strip identity ([#862](https://github.com/MongLong0214/logic-pro-mcp/issues/862)), bus and aux creation ([#967](https://github.com/MongLong0214/logic-pro-mcp/issues/967)), individual routing changes ([#291](https://github.com/MongLong0214/logic-pro-mcp/issues/291)) and complete project repairs ([#971](https://github.com/MongLong0214/logic-pro-mcp/issues/971)). |
| MIDI and transport | Finish the live runs for input contracts ([#1692](https://github.com/MongLong0214/logic-pro-mcp/issues/1692)) and background commands ([#1516](https://github.com/MongLong0214/logic-pro-mcp/issues/1516)). Bind note reads to their target ([#302](https://github.com/MongLong0214/logic-pro-mcp/issues/302)) before transforming notes ([#303](https://github.com/MongLong0214/logic-pro-mcp/issues/303)). |
| Editing and export | Chord Track writes ([#1588](https://github.com/MongLong0214/logic-pro-mcp/issues/1588)), tempo maps ([#304](https://github.com/MongLong0214/logic-pro-mcp/issues/304)), Flex Pitch ([#305](https://github.com/MongLong0214/logic-pro-mcp/issues/305)), automation points ([#884](https://github.com/MongLong0214/logic-pro-mcp/issues/884)) and relative automation trim ([#1723](https://github.com/MongLong0214/logic-pro-mcp/issues/1723)). |
| Evidence and releases | Verify the same release artifact ([#284](https://github.com/MongLong0214/logic-pro-mcp/issues/284)), publish retrievable evidence ([#816](https://github.com/MongLong0214/logic-pro-mcp/issues/816)), compare labels across locales ([#1028](https://github.com/MongLong0214/logic-pro-mcp/issues/1028)), automate recovery ([#1403](https://github.com/MongLong0214/logic-pro-mcp/issues/1403)), require live acceptance ([#1586](https://github.com/MongLong0214/logic-pro-mcp/issues/1586)) and establish track focus before qualification ([#1605](https://github.com/MongLong0214/logic-pro-mcp/issues/1605)). |
