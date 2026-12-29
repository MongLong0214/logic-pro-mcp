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

33 items in 11 issues and one pull request. The [milestone](https://github.com/MongLong0214/logic-pro-mcp/milestone/17) shows the progress.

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

### Proof on a running Logic

On the final build, after everything else.

| | Item | What it brings | Needs | Specification |
| --- | --- | --- | --- | --- |
| 31 | 60 tracks, and other languages | The same for large sessions, and in Korean and French. | 10, 22 | [#1688](https://github.com/MongLong0214/logic-pro-mcp/issues/1688) |
| 32 | Stops, and a project that changed | Nothing is lost or written twice when something goes wrong. | 1, 2, 10 | [#971](https://github.com/MongLong0214/logic-pro-mcp/issues/971) |
| 33 | Commands that never ran on 13.0.1 | What the documentation offers has been seen to work. |  | [#1697](https://github.com/MongLong0214/logic-pro-mcp/issues/1697) |

Also agreed for this release:

- [#2038](https://github.com/MongLong0214/logic-pro-mcp/pull/2038): list, read and set plug-ins on output and Aux strips by their `mix_` reference.
- A shorter way up for a Send that starts at a low level, which takes about 11 seconds in v3.24.0 ([#2046](https://github.com/MongLong0214/logic-pro-mcp/issues/2046)).

### Order of work

1. The defects 1 to 9, and 25. They stand alone, except that 5 comes before 6.
2. The chain for real sessions: 2, 14, 23, 20, 10, 22, 21. In this order.
3. The remaining commands in any order, 3 before 26.
4. 11 last: organizing is switched on for everybody when the chain is proved.
5. The runs 31 to 33 on the final build.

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

### What done means

An item is done when it was checked on the final build, on a running Logic Pro where it touches Logic, by a reading that does not come from the command itself. A command that refuses safely does not count as done. The release waits for the defects; another item that is not ready moves to the next release with its reason.

## Later

| Area | Open work | Why not now |
| --- | --- | --- |
| Track stacks | Changing the members of a folder while its header stays the same ([#969](https://github.com/MongLong0214/logic-pro-mcp/issues/969)) | No way is known; 21 makes a new header |
| Without clicks or focus | More commands that work while another application is in front ([#1906](https://github.com/MongLong0214/logic-pro-mcp/issues/1906)) | Goes on step by step beside the releases |
| Tempo | Smart Tempo and more than single tempo events ([#304](https://github.com/MongLong0214/logic-pro-mcp/issues/304)) | Single events are in v3.24.0 |
| Flex Pitch | More than pitch shifts of isolated tones ([#305](https://github.com/MongLong0214/logic-pro-mcp/issues/305)) | Needs a reading of the analysed notes |
| Plug-ins of other makers | More than the Mix value of Raum ([#306](https://github.com/MongLong0214/logic-pro-mcp/issues/306)) | Each plug-in has to be proved by itself |
| Creator Studio | Reports and runs from people who have it ([#2048](https://github.com/MongLong0214/logic-pro-mcp/issues/2048), [#1546](https://github.com/MongLong0214/logic-pro-mcp/issues/1546), [#1967](https://github.com/MongLong0214/logic-pro-mcp/issues/1967)) | We have the desktop version only |
| macOS 27 | A report of denied permissions with the Codex app ([#2051](https://github.com/MongLong0214/logic-pro-mcp/issues/2051)) | Cause not found, waiting for the reporter |
| Rebuilding a song from its recording | Reach the sound limits for every part ([#1749](https://github.com/MongLong0214/logic-pro-mcp/issues/1749), [#1756](https://github.com/MongLong0214/logic-pro-mcp/issues/1756)), and finish the proof for direct edits ([#1757](https://github.com/MongLong0214/logic-pro-mcp/issues/1757)) | Two of three songs reach the limits |
| Map of Logic's interface | One registry of how each control is found, used and read back ([#1921](https://github.com/MongLong0214/logic-pro-mcp/issues/1921)) | The list exists, the measured evidence per control does not |
| Release evidence | The same artifact is qualified and published ([#284](https://github.com/MongLong0214/logic-pro-mcp/issues/284)), anybody can fetch and check the evidence ([#816](https://github.com/MongLong0214/logic-pro-mcp/issues/816)), one verifier judges every language ([#1028](https://github.com/MongLong0214/logic-pro-mcp/issues/1028)) | The first two are judged on the published files of v3.24.0 |
