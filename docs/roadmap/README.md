# Roadmap

What we build after v3.24.0, in which order, and why.

## Where to find what

Each kind of information has one home. If two places disagree, the one named here is right.

| Question | Where |
| --- | --- |
| What comes next, and in which order? | This page |
| How is an item built, and when is it done? | The body of its issue, linked below |
| What does a command accept and answer today? | [API.md](../API.md) and [COMMAND-PARAMETERS.md](../COMMAND-PARAMETERS.md) |
| What has been proved on the current Logic Pro? | [NOT_QUALIFIED_ON_LOGIC13.md](../qualification/NOT_QUALIFIED_ON_LOGIC13.md) lists what has not |
| How does Logic behave, and who measured it? | [observations](../observations/SCHEMA.md) and [canon](../canon/README.md) |
| What changed in a release? | [CHANGELOG](../../CHANGELOG.md) |

## v3.25.0

**Goal.** An assistant can tidy up a session as people really have them, with folders, Aux tracks and equal names, from one plan that the user approves. And every answer of the server can be believed: what was not read is not shown as a reading, and what was not proved is not called verified.

**The aim: after this release, no issue that we can settle ourselves stays open.** Four issues that need the Macs of their reporters run [beside the releases](#beside-the-releases), and what takes longer has moved to [v3.26.0](#v3260). The [milestone](https://github.com/MongLong0214/logic-pro-mcp/milestone/17) shows the progress. The release is planned for 3 January 2027.

### Defects

Wrong results or wrong answers. They come first.

| | Item | What it brings | Needs | Specification |
| --- | --- | --- | --- | --- |
| 1 | A cancelled plan does not put the colors back | Stopping a run leaves the colors as they were. |  | [#971](https://github.com/MongLong0214/logic-pro-mcp/issues/971) |
| 2 | One folded stack makes every track color unknown | Colors can be read in a session with folded stacks, and a tidy session can be tidied again. |  | [#970](https://github.com/MongLong0214/logic-pro-mcp/issues/970) |
| 3 | Quantize refuses when anything lies outside the window | Quantize works in a large project, not only in one that fits the window. |  | [#2059](https://github.com/MongLong0214/logic-pro-mcp/issues/2059) |
| 4 | Cancelling `play_sequence` does not stop the notes | Stop means stop. |  | [#2057](https://github.com/MongLong0214/logic-pro-mcp/issues/2057) |
| 5 | Values that were not read look like readings | A tempo of 120 in an answer is the tempo of the song. |  | [#2053](https://github.com/MongLong0214/logic-pro-mcp/issues/2053) |
| 6 | A failed region read answers "no regions" | "No regions" means that there are none. |  | [#2053](https://github.com/MongLong0214/logic-pro-mcp/issues/2053) |
| 7 | A new instrument or Drummer track is "verified" without its type | The answer says whether the new track is what was asked for. |  | [#2056](https://github.com/MongLong0214/logic-pro-mcp/issues/2056) |
| 8 | Subscriptions can't be trusted | A notice means a change, and an idle server stays quiet. |  | [#2054](https://github.com/MongLong0214/logic-pro-mcp/issues/2054) |
| 9 | The counts in `server.json` and on the website are edited by hand | The registry and the website show the right numbers. |  | [#2062](https://github.com/MongLong0214/logic-pro-mcp/issues/2062) |

### Tidying up a real session

Inspect, one approved plan, one apply.

| | Item | What it brings | Needs | Specification |
| --- | --- | --- | --- | --- |
| 10 | Sessions that already have stacks, Aux rows or unclassified tracks | A session with old folders and Aux tracks can be organized in place. | 2, 14, 20, 23 | [#1688](https://github.com/MongLong0214/logic-pro-mcp/issues/1688) |
| 11 | Session repair on by default | Organizing works after a normal installation. |  | [#971](https://github.com/MongLong0214/logic-pro-mcp/issues/971) |
| 12 | Plans that live long enough to be read | There is time to read a plan before approving it. |  | [#1688](https://github.com/MongLong0214/logic-pro-mcp/issues/1688) |
| 13 | Two calls instead of three | One call for the plan, one to apply it. |  | [#1688](https://github.com/MongLong0214/logic-pro-mcp/issues/1688) |
| 14 | Keep the members of old stacks as they are, and leave tracks out | Folders arranged by hand and named exceptions are left alone. | 2 | [#1688](https://github.com/MongLong0214/logic-pro-mcp/issues/1688) |
| 15 | Choose the color and the order of the groups | Vocals in the color you like, drums first. | 20 | [#1688](https://github.com/MongLong0214/logic-pro-mcp/issues/1688) |
| 16 | Rules for names and groups | A name you give is used, and two tracks never end up with one name. |  | [#1688](https://github.com/MongLong0214/logic-pro-mcp/issues/1688) |
| 17 | A preview that shows only what changes | The preview is as long as the change. | 2, 10, 14 | [#1688](https://github.com/MongLong0214/logic-pro-mcp/issues/1688) |
| 18 | More signs for groups | Korean, Japanese and Chinese names and more instruments find their group. |  | [#1688](https://github.com/MongLong0214/logic-pro-mcp/issues/1688) |
| 19 | Answers of a long or stopped run | An assistant knows whether to wait, to go on or to look again. |  | [#971](https://github.com/MongLong0214/logic-pro-mcp/issues/971) |

### Stacks, order and colors

| | Item | What it brings | Needs | Specification |
| --- | --- | --- | --- | --- |
| 20 | Move a track to any place | Tracks stand in the order you want. |  | [#969](https://github.com/MongLong0214/logic-pro-mcp/issues/969) |
| 21 | Add tracks to a folder stack and take them out | A track goes into a folder, or out of it. | 20, 22 | [#969](https://github.com/MongLong0214/logic-pro-mcp/issues/969) |
| 22 | Name a new stack | Folders are called Vocals and Drums, not Sub 1 and Sub 2. |  | [#969](https://github.com/MongLong0214/logic-pro-mcp/issues/969) |
| 23 | Tracks with the same name | Two tracks called Kick are no obstacle. | 2 | [#969](https://github.com/MongLong0214/logic-pro-mcp/issues/969) |
| 24 | Color several tracks at once | Thirty tracks are colored with one request. |  | [#970](https://github.com/MongLong0214/logic-pro-mcp/issues/970) |

### Other commands and connections

| | Item | What it brings | Needs | Specification |
| --- | --- | --- | --- | --- |
| 25 | An exact name wins | "Select Bass" selects Bass, also beside Bass DI. |  | [#2056](https://github.com/MongLong0214/logic-pro-mcp/issues/2056) |
| 26 | Quantize several regions | One request quantizes a whole selection. | 3 | [#2059](https://github.com/MongLong0214/logic-pro-mcp/issues/2059) |
| 27 | Check where a copy, paste, split or join lands | A pasted part is proved to stand where it belongs. |  | [#2059](https://github.com/MongLong0214/logic-pro-mcp/issues/2059) |
| 28 | Unsaved changes and moves made by hand | An assistant sees what you do by hand. | 5 | [#2053](https://github.com/MongLong0214/logic-pro-mcp/issues/2053) |
| 29 | Take over the MIDI ports of a server that ended | The second client can play notes once the first one is closed. |  | [#2057](https://github.com/MongLong0214/logic-pro-mcp/issues/2057) |
| 30 | Permission problems: the doctor overhaul | A permission problem is explained in the app where it happens. |  | [#2052](https://github.com/MongLong0214/logic-pro-mcp/pull/2052) |

### Tempo, Flex Pitch, plug-ins and songs

What was still open in the older issues.

| | Item | What it brings | Needs | Specification |
| --- | --- | --- | --- | --- |
| 34 | Project tempo mode | An assistant knows whether a recording will change the tempo of the song, and can decide it. |  | [#304](https://github.com/MongLong0214/logic-pro-mcp/issues/304) |
| 35 | Flex & Follow of an audio region | You decide which audio follows the tempo. | 34 | [#304](https://github.com/MongLong0214/logic-pro-mcp/issues/304) |
| 36 | Prove the other Flex Pitch edits by sound | A louder, longer or calmer note is proved, not only stored. |  | [#305](https://github.com/MongLong0214/logic-pro-mcp/issues/305) |
| 37 | Two more plug-ins of other makers | Knobs of more plug-ins than Apple's and Raum. |  | [#306](https://github.com/MongLong0214/logic-pro-mcp/issues/306) |
| 38 | Direct note edits, proved on a real song | One wrong note in a rebuilt song is corrected, and the rest stays as it was. |  | [#1757](https://github.com/MongLong0214/logic-pro-mcp/issues/1757) |
| 39 | Evidence for every route in the interface map | After an update of Logic it is clear which commands are touched. |  | [#1921](https://github.com/MongLong0214/logic-pro-mcp/issues/1921) |

### Proof on a running Logic

On the final build, after everything else.

| | Item | What it brings | Needs | Specification |
| --- | --- | --- | --- | --- |
| 31 | 60 tracks, and other languages | The same for large sessions, and in Korean and French. | 10, 22 | [#1688](https://github.com/MongLong0214/logic-pro-mcp/issues/1688) |
| 32 | Stops, and a project that changed | Nothing is lost or written twice when something goes wrong. | 1, 2, 10 | [#971](https://github.com/MongLong0214/logic-pro-mcp/issues/971) |
| 33 | Commands that never ran on 13.0.1 | What the documentation offers has been seen to work. |  | [#1697](https://github.com/MongLong0214/logic-pro-mcp/issues/1697) |

Also agreed for this release:

- [#2038](https://github.com/MongLong0214/logic-pro-mcp/pull/2038): list, read and set plug-ins on output and Aux strips by their `mix_` reference.

This issue has no item of its own and closes with one above: [#1028](https://github.com/MongLong0214/logic-pro-mcp/issues/1028) with 33.

### Schedule

Code is written in four lanes at the same time. Logic is one program on one Mac, so its measurements run one after the other, day and night, and nothing waits for them that can go on without them.

| Date | On a running Logic | Beside it, without Logic |
| --- | --- | --- |
| 30 and 31 December | What was "to be measured first", and the defects 1 to 9. v3.24.0 is released | The code of nearly all items |
| 1 January | Every item in English, then in Korean and French. 33 in the other languages | Repairs of what the measurements show |
| 2 January | At noon it is decided what stands. In the evening the sources are frozen, and the final build is checked | Changelog, documentation, website |
| 3 January | The final build in all ten languages. Release in the evening | |

An item that does not stand at noon on 2 January is named here with its reason and moves to v3.26.0.

### To be measured first

These items rest on something we have not seen Logic do yet. The measurement comes before the code.

| Item | Question |
| --- | --- |
| 7 | How does the region of a new Session Player track read? |
| 20, 21 | What else changes in the saved file when a folder is made and dissolved, and what is lost on its header? |
| 22 | Can the header of a folded folder be renamed like a track? |
| 23 | Does the selection in the Mixer reach the right one of two equal names? |
| 26, 27 | Does selecting a region move the track selection, and where does Repeat put several regions? |
| 28 | How long does a fresh reading of the Mixer take with 60 tracks? |
| 29 | Does Logic accept the control surface of the second server without a new setup? |
| 34, 35 | Where do the tempo mode and Flex & Follow read, and which entries do they have? |
| 36 | How long is the cross-fade that Logic draws at a moved note? |
| 37 | Which installed plug-ins show sliders in the Controls view? |

### What done means

An item is done when it was checked on the final build, on a running Logic Pro where it touches Logic, by a reading that does not come from the command itself. A command that refuses safely does not count as done.

## v3.26.0

| Issue | What it is about | Why not in v3.25.0 |
| --- | --- | --- |
| [#1749](https://github.com/MongLong0214/logic-pro-mcp/issues/1749), [#1756](https://github.com/MongLong0214/logic-pro-mcp/issues/1756) | Your recording becomes a Logic project that sounds like it, and is corrected in steps | It has to be proved on songs it was not built with, and that takes longer |
| [#2046](https://github.com/MongLong0214/logic-pro-mcp/issues/2046) | A shorter way up for a Send that starts at a low level | It works since v3.24.0, but takes about 11 seconds |
| [#1906](https://github.com/MongLong0214/logic-pro-mcp/issues/1906) | Drive Logic without clicks or focus | The remaining steps |
| [#2067](https://github.com/MongLong0214/logic-pro-mcp/issues/2067) | Levels, gain reduction and loudness during playback | A new request; its measurements have begun |
| [#2068](https://github.com/MongLong0214/logic-pro-mcp/issues/2068) | The automation permission when another application starts the server | A new report |

## Beside the releases

We have neither Creator Studio nor macOS 27. These issues need the people who reported them, so no release waits for them. Every report is answered, what it shows is repaired in the next release, and a preview is offered to try it.

| Issue | What it is about | Next step |
| --- | --- | --- |
| [#2048](https://github.com/MongLong0214/logic-pro-mcp/issues/2048) | Creator Studio: what works, and a test run for people who have it | The Send menu that stays open, with the next preview |
| [#1546](https://github.com/MongLong0214/logic-pro-mcp/issues/1546) | Creator Studio: offer of live tests | Waiting for the reporter |
| [#1967](https://github.com/MongLong0214/logic-pro-mcp/issues/1967) | Creator Studio on macOS 27.3: `select` answers too early, keystrokes are blocked | The longer wait in v3.24.0 |
| [#2051](https://github.com/MongLong0214/logic-pro-mcp/issues/2051) | Codex on macOS 27.3 gets no permissions | Waiting for the reporter |

## Not planned

| What | Why |
| --- | --- |
| Changing the members of a folder while its header stays the same | No way is known in Logic. Item 21 makes a new header instead |
| A beat detector of our own, hints and locks for Smart Tempo | Logic analyses the tempo itself; item 34 switches that on |
| A proof for changed formants | A changed timbre has no agreed number |
| Whole plug-ins of other makers, without a measurement per value | A value that was not measured can't be written safely |
| A crawl of all of Logic's interface | A control is measured when a command needs it |
