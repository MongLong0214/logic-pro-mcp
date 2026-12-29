# Roadmap

What comes after v3.24.0. What each release brought is in the [CHANGELOG](../../CHANGELOG.md).

This page is the project index for open work; it supersedes [#308](https://github.com/MongLong0214/logic-pro-mcp/issues/308). The [architecture decision records](../adr/README.md) hold the design history.

## v3.25.0

34 items in 11 issues and one pull request. What an item needs, how it is accepted and whether it is done stands in its issue; the [milestone](https://github.com/MongLong0214/logic-pro-mcp/milestone/17) shows the progress. The defects come first, the missing runs last, on the final build.

| | Item | Where |
| --- | --- | --- |
| 1 | A cancelled plan does not put the colors back (defect) | [#971](https://github.com/MongLong0214/logic-pro-mcp/issues/971) |
| 2 | One folded stack makes every track color unknown (defect) | [#970](https://github.com/MongLong0214/logic-pro-mcp/issues/970) |
| 3 | Quantize refuses when anything lies outside the window (defect) | [#2059](https://github.com/MongLong0214/logic-pro-mcp/issues/2059) |
| 4 | Cancelling `play_sequence` sends all remaining notes at once (defect) | [#2057](https://github.com/MongLong0214/logic-pro-mcp/issues/2057) |
| 5 | Values that were not read look like readings (defect) | [#2053](https://github.com/MongLong0214/logic-pro-mcp/issues/2053) |
| 6 | A failed region read answers "no regions" (defect) | [#2053](https://github.com/MongLong0214/logic-pro-mcp/issues/2053) |
| 7 | A new instrument or Drummer track is "verified" without its type (defect) | [#2056](https://github.com/MongLong0214/logic-pro-mcp/issues/2056) |
| 8 | Subscriptions can't be trusted (defect) | [#2054](https://github.com/MongLong0214/logic-pro-mcp/issues/2054) |
| 9 | The counts in `server.json` and on the website are edited by hand (defect) | [#2062](https://github.com/MongLong0214/logic-pro-mcp/issues/2062) |
| 10 | Sessions that already have stacks, Aux rows or unclassified tracks | [#1688](https://github.com/MongLong0214/logic-pro-mcp/issues/1688) |
| 11 | Session repair on by default | [#971](https://github.com/MongLong0214/logic-pro-mcp/issues/971) |
| 12 | Plans that live long enough to be read | [#1688](https://github.com/MongLong0214/logic-pro-mcp/issues/1688) |
| 13 | Two calls instead of three | [#1688](https://github.com/MongLong0214/logic-pro-mcp/issues/1688) |
| 14 | Keep the members of old stacks as they are, and leave tracks out | [#1688](https://github.com/MongLong0214/logic-pro-mcp/issues/1688) |
| 15 | Choose the color and the order of the groups | [#1688](https://github.com/MongLong0214/logic-pro-mcp/issues/1688) |
| 16 | Rules for names and groups | [#1688](https://github.com/MongLong0214/logic-pro-mcp/issues/1688) |
| 17 | A preview that shows only what changes | [#1688](https://github.com/MongLong0214/logic-pro-mcp/issues/1688) |
| 18 | More signs for groups | [#1688](https://github.com/MongLong0214/logic-pro-mcp/issues/1688) |
| 19 | Answers of a long or stopped run | [#971](https://github.com/MongLong0214/logic-pro-mcp/issues/971) |
| 20 | Move a track to any place | [#969](https://github.com/MongLong0214/logic-pro-mcp/issues/969) |
| 21 | Add tracks to a folder stack and take them out | [#969](https://github.com/MongLong0214/logic-pro-mcp/issues/969) |
| 22 | Name a new stack | [#969](https://github.com/MongLong0214/logic-pro-mcp/issues/969) |
| 23 | Tracks with the same name | [#969](https://github.com/MongLong0214/logic-pro-mcp/issues/969) |
| 24 | Color several tracks at once | [#970](https://github.com/MongLong0214/logic-pro-mcp/issues/970) |
| 25 | An exact name wins | [#2056](https://github.com/MongLong0214/logic-pro-mcp/issues/2056) |
| 26 | Stereo Out by name | [#2056](https://github.com/MongLong0214/logic-pro-mcp/issues/2056) |
| 27 | Quantize several regions | [#2059](https://github.com/MongLong0214/logic-pro-mcp/issues/2059) |
| 28 | Check where a copy, paste, split or join lands | [#2059](https://github.com/MongLong0214/logic-pro-mcp/issues/2059) |
| 29 | Unsaved changes and moves made by hand | [#2053](https://github.com/MongLong0214/logic-pro-mcp/issues/2053) |
| 30 | Take over the MIDI ports of a server that ended | [#2057](https://github.com/MongLong0214/logic-pro-mcp/issues/2057) |
| 31 | Permission problems: the doctor overhaul | [#2052](https://github.com/MongLong0214/logic-pro-mcp/pull/2052) |
| 32 | 60 tracks, and other languages | [#1688](https://github.com/MongLong0214/logic-pro-mcp/issues/1688) |
| 33 | Stops, and a project that changed | [#971](https://github.com/MongLong0214/logic-pro-mcp/issues/971) |
| 34 | Commands that never ran on 13.0.1 | [#1697](https://github.com/MongLong0214/logic-pro-mcp/issues/1697) |

Also agreed for this release:

- [#2038](https://github.com/MongLong0214/logic-pro-mcp/pull/2038): plug-ins on the main output strip with `strip: "stereo_out"`.
- A shorter way up for a Send that starts at a low level ([#2046](https://github.com/MongLong0214/logic-pro-mcp/issues/2046)).

## Later

| Area | Open work |
| --- | --- |
| Track stacks | Changing the members of a folder stack while its header stays the same ([#969](https://github.com/MongLong0214/logic-pro-mcp/issues/969)). No way is known yet. |
| Without clicks or focus | More commands that work while another application is in front ([#1906](https://github.com/MongLong0214/logic-pro-mcp/issues/1906)). |
| Tempo | Smart Tempo and more than single tempo events ([#304](https://github.com/MongLong0214/logic-pro-mcp/issues/304)). |
| Flex Pitch | More than pitch shifts of isolated tones ([#305](https://github.com/MongLong0214/logic-pro-mcp/issues/305)). |
| Plug-ins of other makers | More than the Mix value of Raum ([#306](https://github.com/MongLong0214/logic-pro-mcp/issues/306)). |
| Creator Studio | Reports and runs from people who have it ([#2048](https://github.com/MongLong0214/logic-pro-mcp/issues/2048), [#1546](https://github.com/MongLong0214/logic-pro-mcp/issues/1546), [#1967](https://github.com/MongLong0214/logic-pro-mcp/issues/1967)). |
| macOS 27 | A report of denied permissions with the Codex app, cause not found yet ([#2051](https://github.com/MongLong0214/logic-pro-mcp/issues/2051)). |
| Rebuilding a song from its recording | Reach the sound limits for every part ([#1749](https://github.com/MongLong0214/logic-pro-mcp/issues/1749), [#1756](https://github.com/MongLong0214/logic-pro-mcp/issues/1756)), and finish the proof for direct edits ([#1757](https://github.com/MongLong0214/logic-pro-mcp/issues/1757)). |
| Map of Logic's interface | One registry of how each control is found, used and read back ([#1921](https://github.com/MongLong0214/logic-pro-mcp/issues/1921)). |
| Release evidence | The same artifact is qualified and published ([#284](https://github.com/MongLong0214/logic-pro-mcp/issues/284)), anybody can fetch and check the evidence ([#816](https://github.com/MongLong0214/logic-pro-mcp/issues/816)), and one verifier judges every language ([#1028](https://github.com/MongLong0214/logic-pro-mcp/issues/1028)). |
