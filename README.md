# Logic Pro MCP

A local [Model Context Protocol](https://modelcontextprotocol.io) server that lets an MCP client (Claude Code, Claude Desktop, Cursor, Codex, VS Code and others) drive Logic Pro on macOS: transport, tracks, mixer, MIDI, plug-ins, navigation, project lifecycle and audio-file analysis. It talks to the client over stdio, and every write is checked against what Logic reports back.

<p align="center">
  <a href="https://claude.com/contact-sales/claude-for-oss"><img src="https://img.shields.io/badge/Claude_for_Open_Source-Selected-D97757.svg?style=flat-square&logo=anthropic&logoColor=white" alt="Claude for Open Source — Selected" /></a>
  <img src="https://img.shields.io/badge/published_stable-v3.23.0-blue.svg?style=flat-square" />
</p>

<p align="center">
  <a href="docs/media/logic-pro-mcp-demo.mp4"><img src="docs/media/logic-pro-mcp-demo.gif" width="720" alt="Logic Pro MCP launch film: a real Claude Code session drives Logic Pro from plain-language requests, setting the tempo, panning and bringing in five parts, and every change shown is read back. Click for the full two minute film with sound." /></a>
  <br /><sub>A real Claude Code session, live on Logic Pro 13.0 with v3.19.0, at 1.0x. Click for the <a href="docs/media/logic-pro-mcp-demo.mp4">2 min film with sound</a>.</sub>
</p>

[Install](#install) · [Register a client](#register-with-an-mcp-client) · [Permissions](#permissions) · [Tools](#tools-and-operations) · [Safety model](#safety-model) · [What changed in 3.23.0](#what-changed-in-3230) · [Demo](docs/media/logic-pro-mcp-demo.mp4)

> ### 🏆 Selected for Anthropic's [Claude for Open Source](https://claude.com/contact-sales/claude-for-oss) program
> Logic Pro MCP has been **officially selected for Anthropic's Claude for Open Source program** — recognition from the makers of Claude that this project is open-source work worth supporting. This server is built with Claude, for Claude-powered agents — and is now officially supported by the program.

Found a bug? [Open an issue](https://github.com/MongLong0214/logic-pro-mcp/issues/new/choose). Want to fix it? [Open a pull request](https://github.com/MongLong0214/logic-pro-mcp/compare).

## At a Glance

| Item | Value |
|------|-------|
| Server version | 3.23.1 (`ServerConfig.serverVersion`), not yet published |
| Release state | **Current published stable**: [`v3.23.0`](https://github.com/MongLong0214/logic-pro-mcp/releases/tag/v3.23.0) (Homebrew, MCP registry, GitHub) |
| Logic Pro | Desktop Logic Pro (`com.apple.logic10`). The current version is declared once, in `AXLocalePolicy.currentLogicVersion`, and `LogicProSupport.latestValidatedLogicVersion` is derived from it (Logic 13.0 build 7801 is what `docs/canon/MANIFEST.json` pins today); the supported floor is 12.0.1 (`minimumSupportedLogicVersion`), best effort. Logic Pro Creator Studio (`com.apple.mobilelogic`) is supported; not yet qualified on a Creator Studio host (verification pending) |
| macOS | 14 or later (`Package.swift`: `.macOS(.v14)`) |
| Architecture | Release package is universal (`arm64` and `x86_64`, `LogicProMCP-macOS-universal.tar.gz`) |
| Source build | Swift 6 toolchain (`swift-tools-version: 6.0`) |
| Surface | All 10 tools, 19 resources, 12 templates; 151 registered operations |
| Read resources | 19 static resources: health, transport, Tempo List, tracks, mixer, markers, project info/audit/cleanup plan, MIDI ports, MCU state, library inventory, stock plugins and instruments, Session Players, workflow skills |
| Resource templates | 12 templates: operation catalog, per-track, region, mixer strip, plug-in and instrument lookup/search, Session Player, session plan, workflow lookup/search |

`v3.23.0` is the current published stable on Homebrew, the MCP registry and GitHub. The source is at 3.23.1, which is not published yet. The Formula and `server.json` name it, and the installer URLs below pin it. The 3.23.0 installer line is also in [docs/SETUP.md](docs/SETUP.md).

## Install

### Homebrew

```bash
brew tap MongLong0214/logic-pro-mcp https://github.com/MongLong0214/logic-pro-mcp
brew trust monglong0214/logic-pro-mcp   # Homebrew 6.0+ only
brew install logic-pro-mcp
```

The Formula pins the release tarball URL and its SHA256. Upgrade with `brew update && brew upgrade logic-pro-mcp`.

### MCP registry

`server.json` publishes this server's metadata as `io.github.MongLong0214/logic-pro-mcp`. The record names the published registry release (`v3.23.0`), the same release the Formula names. The record is metadata-only: it points at the Homebrew install above and the GitHub release, and does not install anything itself.

### Pinned shell installer

The installer is fail-closed: it refuses to run without an explicit `LOGIC_PRO_MCP_SHA256` archive pin. It verifies the downloaded `LogicProMCP-macOS-universal.tar.gz` archive before extraction. Copy the pin from the LogicProMCP-macOS-universal.tar.gz SHA256SUMS entry of the release:

```bash
curl -fsSL https://raw.githubusercontent.com/MongLong0214/logic-pro-mcp/v3.23.0/Scripts/install.sh -o install.sh
# inspect install.sh, then:
LOGIC_PRO_MCP_SHA256=<paste the SHA256SUMS entry for the universal archive> bash install.sh
```

To accept fetching the checksum from the same release as the archive, opt in explicitly:

```bash
LOGIC_PRO_MCP_ALLOW_SAME_ORIGIN=1 \
bash <(curl -fsSL https://raw.githubusercontent.com/MongLong0214/logic-pro-mcp/v3.23.0/Scripts/install.sh)
```

By default the installer also registers the server with Claude Code and fails if the `claude` CLI is missing; set `LOGIC_PRO_MCP_REGISTER_CLAUDE=0` to skip that. See [SECURITY.md](SECURITY.md#installer-trust-model) for the trust tiers.

### Verify the downloaded release

Use a trusted checkout that contains the release tag. Set `VERSION` to the release tag (including the `v`) and `TAG_OBJECT` to its full annotated tag object ID from an independent trusted source. The commit ID and an adjacent checksum cannot substitute for this pin.

```bash
work=$(mktemp -d)
gh release download "$VERSION" --repo MongLong0214/logic-pro-mcp --dir "$work/assets"
git --no-replace-objects cat-file tag "$TAG_OBJECT" > "$work/tag"
python3 Scripts/release-verify-candidate.py public --version "$VERSION" \
  --tag-object "$TAG_OBJECT" --tag-file "$work/tag" --directory "$work/assets"
```

The verifier reconstructs the ordered release manifest, checks its digest against the pinned tag and compares the executable inside each package with the standalone download. It runs no downloaded code. This verifies the published bytes. It does not authenticate the tag author or independently prove any live test result.

### Build from source

```bash
git clone https://github.com/MongLong0214/logic-pro-mcp.git
cd logic-pro-mcp
swift build -c release
```

The binary is `.build/release/LogicProMCP`. A local build is ad-hoc signed, so every rebuild is a new identity to macOS and Accessibility/Automation must be granted again. Release binaries are signed with the project certificate instead, so their grants carry over to later releases when the binary stays at the same path, as the Claude Desktop `.mcpb` install does; a Homebrew upgrade moves it to a new `Cellar` path and needs a new grant (see [SECURITY.md](SECURITY.md#deployment-security)).

## Register with an MCP client

Claude Code:

```bash
claude mcp add --scope user logic-pro -- LogicProMCP
```

Cursor, VS Code, Codex and any other client that accepts a stdio server entry use the same shape. Where the config file lives and which key wraps it is defined by each client:

```json
{
  "mcpServers": {
    "logic-pro": {
      "command": "LogicProMCP"
    }
  }
}
```

Which app needs the macOS permissions depends on the client. Claude Code in a terminal, Cursor and VS Code pass their own grants to the server they start. Claude Desktop starts the server as its own privacy principal, so the grants must be on `LogicProMCP` itself (see [Claude Desktop](#claude-desktop)).

### Claude Desktop

One click: download `LogicProMCP.mcpb` from the [latest release](https://github.com/MongLong0214/logic-pro-mcp/releases/latest) and open it. Claude Desktop shows the extension and its tools; choose Install.

Manual: install with Homebrew (above), then add this to `~/Library/Application Support/Claude/claude_desktop_config.json` and restart Claude Desktop:

```json
{
  "mcpServers": {
    "logic-pro": {
      "command": "/opt/homebrew/bin/LogicProMCP"
    }
  }
}
```

Claude Desktop needs the absolute path. Use the Homebrew or `.mcpb` binary, not one downloaded with a browser: a browser marks it quarantined, and macOS then blocks it because it is not notarized.

Permissions: open Logic Pro, then run the command below once. It shows the real macOS prompts as `LogicProMCP` itself, the way Claude Desktop starts it, and prints what was granted.

```bash
# Homebrew install:
LogicProMCP --request-permissions
# .mcpb install:
~/Library/Application\ Support/Claude/Claude\ Extensions/local.mcpb.monglong0214.logic-pro-mcp/server/LogicProMCP --request-permissions
```

In System Settings > Privacy & Security, the entries are named `LogicProMCP` under Accessibility and under Automation (Logic Pro and System Events). Release binaries are signed with the project certificate under a fixed identifier, so with the `.mcpb` install, which keeps the same folder on update, the grants carry over to later releases. The first signed release is the exception: grants made for an earlier, ad-hoc-signed binary do not carry over, so grant once more after installing it. A Homebrew install lives in a versioned folder (`Cellar/logic-pro-mcp/<version>`), and macOS records a command-line tool's grant with its path, so with the manual config run `LogicProMCP --request-permissions` again after each `brew upgrade`.

For a source build, set `command` to the absolute path of `.build/release/LogicProMCP`.

### Two launches of one server

Claude Desktop can start the same configured server twice (chat and Code/Cowork). Since #1568 only one process reserves the virtual MIDI port group (CoreMIDI, MCU, Key Commands, Scripter); the other keeps its MIDI channels degraded rather than taking a subset of the ports. MIDI endpoints are also created only when a route first needs them, so `logic_system health` reports those channels unavailable until then. A process that lost the reservation does not take over later: stop the competing launch and restart the one you want. No Logic or permission change is needed. Details: [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md#duplicate-server-launches-and-midi-ownership).

## Permissions

Grant these to the process macOS evaluates for the server, the **TCC principal** that `logic_system permissions` or `LogicProMCP --check-permissions` names when run from your client (the client app, or the `LogicProMCP` binary itself when the client disclaims responsibility), in System Settings, Privacy & Security:

- **Accessibility** (on macOS 27.3 and later, **System & App Protection Override**; the Accessibility pane there cannot add the app. Not verified by the maintainers)
- **Automation** for **Logic Pro** and for **System Events**
- **PostEvent** (keyboard-event posting). It is checked and reported separately, because the CGEvent paths need it

Check them:

```bash
LogicProMCP --check-permissions   # prints status, exits non-zero if not ready
LogicProMCP doctor                # full read-only readiness report
```

macOS grants belong to the principal, so run these from the client that will launch the server and see [Troubleshooting](docs/TROUBLESHOOTING.md#which-process-needs-the-permission). Creator Studio's Logic Pro is a distinct app to macOS and needs its own Automation grant. When both are installed the server uses the one in front, else the running one, else desktop; set `LOGIC_PRO_BUNDLE_ID` to pin one.

Other CLI flags (from `LogicProMCP --help`): `--version`, `--help`, `lifecycle <install|update|uninstall> [--json]` (read-only plan), and `--qualify` (live qualification run against the packaged binary; with `--mutate-open-project` it writes to the project Logic has open).

### Setup Doctor

`LogicProMCP doctor` is read-only and safe before the server starts. The `--json` form is a stable machine contract (schema logic_pro_mcp_doctor.v5).

```bash
LogicProMCP doctor                 # human report
LogicProMCP doctor --json          # machine contract
LogicProMCP doctor --strict        # exit codes: 0 ok, 1 failed, 2 manual_action_required, 3 degraded
LogicProMCP doctor --profile core --client claude-desktop
LogicProMCP doctor --check-updates # opt-in network lookup for a newer release
```

`--profile` is one of `core|mixer|keycmd|legacy-scripter|full`; `--client` is one of `claude-code|claude-desktop|cursor|vscode|terminal|custom`. A check that could not run is reported `skipped` with a reason, never as a pass. Only non-pass checks with a concrete remediation are ordered into `fix_plan`; a failure without one is still shown in the `headline` as a terminal outcome. Illustrative output:

```jsonc
{
  "schema": "logic_pro_mcp_doctor.v5",
  "doctor_profile": "core",
  "status": "failed",
  "headline": "Terminal outcome [permissions.accessibility]: Accessibility permission is not granted.",
  "fix_plan": ["install.binary_inventory"],
  "summary": { "total": 26, "passed": 15, "warnings": 1, "failed": 2, "skipped": 8, "manual": 0, "duration_ms": 333 },
  "checks": [ { "id": "binary.path", "status": "pass", "category": "installation", "severity": "info" } /* ... */ ]
}
```

Every check and its remediation is in [docs/SETUP.md](docs/SETUP.md#setup-doctor).

### Verify from your agent

> Check Logic Pro MCP health and list ready channels.

Only programmatically verifiable channels report `ready`. The bundled Key Commands mapping and Scripter assets are references: operations that depend on them report `unattended_unavailable` because their Logic-side setup cannot be confirmed programmatically. Raw MIDI calls stay available when the virtual transport is ready.

## Tools and operations

Ten tools, each taking `{command, params}`. The operation names come from `OperationID` in `Sources/LogicProMCP/Server/OperationRegistry.swift`; the exact per-operation parameters are published at runtime by `logic://system/operations` and documented in [docs/COMMAND-PARAMETERS.md](docs/COMMAND-PARAMETERS.md).

| Tool | Operations | Area |
|------|-----------:|------|
| `logic_transport` | 15 | play, stop, record, pause, rewind, fast forward, continuous wind, cycle, metronome, count-in, autopunch, tempo, locate |
| `logic_tracks` | 22 | create (audio, instrument, drummer, external MIDI), select, rename, delete, duplicate, mute, solo, arm, input monitoring, track stacks, sort, automation, instrument, `record_sequence`, library scan and path resolution |
| `logic_mixer` | 17 | volume, pan, master volume, plug-in insert/remove/parameter, verified output, input-bus and Send routing |
| `logic_plugins` | 9 | verified inventory, host parameter manifest, verified parameter read/write, insert bypass, Channel EQ, parameter-change planning |
| `logic_midi` | 19 | notes, chords, CC, program change, pitch bend, aftertouch, SysEx, MMC, sequence playback, file import, track export, note reads, virtual ports |
| `logic_edit` | 16 | undo, redo, cut, copy, paste, delete, select all, split, join, quantize, bounce in place, normalize, duplicate, region rename |
| `logic_navigate` | 9 | go to bar or marker, marker capture/create/rename/delete, zoom, view toggle |
| `logic_project` | 19 | new, open, save, save as, close, launch, quit, regions, session inspection and repair, audit, cleanup, guarded export plan/run/resume |
| `logic_audio` | 4 | read-only audio-file analysis, spectrum, EQ recommendation, spectrum comparison |
| `logic_system` | 17 | health, permissions, cache refresh, traces, support bundle, help, open-dialog read and answer, Saga preflight/execute/status/cancel, key-command and control-surface setup |

Resources and templates are listed in [docs/API.md](docs/API.md) (all 10 tools, 19 resources, 12 templates, the Honest Contract and verified apply-back).

### What is live-qualified on Logic Pro 13.0

The live gate credits an operation only if the real handler ran, an independent readback was compared, and (for a write) the restore was read back. On Logic Pro 13.0 (build 7801), 121 of the 160 operations are **not** qualified; nothing on that list is reported as qualified. The list, with the reason for each, is [docs/qualification/NOT_QUALIFIED_ON_LOGIC13.md](docs/qualification/NOT_QUALIFIED_ON_LOGIC13.md), generated from [docs/qualification/not-qualified-logic13.json](docs/qualification/not-qualified-logic13.json).

The 17 operations not on the list are: transport play, stop, pause, tempo, cycle, metronome, count-in and `goto_position`; `navigate.goto_bar`; track rename, mute, solo and arm; mixer volume and pan; `midi.list_ports`; and `system.export_support_bundle`. Everything else is listed as not qualified, for reasons such as: the readback is fetched but never compared (read-only analysis and inspection), only a zero-write probe has run (project lifecycle, export, track creation, Saga execution, record), a recipe is refused because Logic 13 behaves differently (undo/redo, marker operations, track select, rewind/fast-forward), or setup needs an owner decision. `project.bounce` and `transport.set_cycle_range` are unsupported by contract. Evidence from earlier Logic versions does not carry over to 13.0.

## Safety model

- **Honest results.** Every mutating call returns one of three states. **State A**: the server wrote to Logic and independently read the result back. **State B**: the action was attempted but could not be verified; check before relying on it. **State C**: it failed and did not land; retry only if `retry_safe` says so.
- **Readback, not trust.** A write is reported confirmed only after a separate read of Logic's own state agrees.
- **Explicit targets.** A track index is an ordinal, not an identity. Prefer `target_ref` from a fresh read; some operations that accept a bare index require `expected_name` so the live header is checked first. Unknown parameter keys are rejected before anything runs.
- **Refusals name their precondition.** When an operation cannot run safely (no open project, a blocking dialog, an unreadable list, missing permission) it refuses with a typed reason instead of guessing, before touching Logic where it can.
- **Restoring what it disturbs.** Operations that open a panel or change selection or view state to read or write something restore it and report what they restored. When restoration cannot be proven, the result says so rather than claiming State A.
- **Timeouts.** A request that times out cannot start a later write behind the caller's back; an effect that may have happened is reported as unknown and unsafe to retry.
- **Consequential operations are confirmed.** For example `export_run` and `apply_session_repair` take an explicit confirmation bound to a plan.

Contract detail: [docs/API.md](docs/API.md) and [docs/COMMAND-PARAMETERS.md](docs/COMMAND-PARAMETERS.md).

## Locales

The server tracks ten Logic UI languages: `en-US`, `ko-KR`, `ja-JP`, `de-DE`, `es-ES`, `fr-FR`, `it-IT`, `pt-BR`, `zh-CN`, `zh-TW`. UI-string matching lives in [docs/locale/ui-labels.json](docs/locale/ui-labels.json), the canon every locale-sensitive locator derives from. Each label records, per locale, whether it was `measured` from a live Logic window or `derived` from Apple's own string tables.

On Logic Pro 13.0, between 130 (`pt-BR`) and 178 (`ko-KR`) of the 284 labels are measured live in each locale; the rest are canon-derived labels: Apple's own string for that key, a strong signal but not a live observation. Track rename limits were measured in all ten locales (#1831). The roadmap ([docs/roadmap/README.md](docs/roadmap/README.md)) tracks per-feature locale campaigns.

## Troubleshooting

Start with `LogicProMCP doctor` and `LogicProMCP --check-permissions`, then see [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md). The items that most often apply:

- **Permissions look granted but fail.** Grants belong to the TCC principal that the permission report names: the client app, or the exact LogicProMCP binary when the client disclaims responsibility. After an upgrade or rebuild, remove only entries for binaries no client launches any more, then grant the measured principal again.
- **Homebrew refuses the tap.** Homebrew 6.0+ needs `brew trust monglong0214/logic-pro-mcp`.
- **MIDI channels degraded or ports missing.** Usually a second server launch holds the port group; stop the duplicate and restart.
- **Health says Logic is not ready.** Logic needs to be running with a project open, no blocking dialog, and not sitting at the project chooser.
- **Key Commands or Scripter operations report `unattended_unavailable`.** Expected: their Logic-side setup cannot be confirmed programmatically.

## Using LogicProMCP as a library

The package exposes the `LogicProMCP` target as the library product `LogicProMCPKit` (since v3.17.0); you `import LogicProMCP`. Almost all of the module is `internal`; the public surface is small (the plug-in preset inspector, the plug-in instance identity census and the Library inventory data model).

```swift
.package(url: "https://github.com/MongLong0214/logic-pro-mcp", from: "3.17.0"),
// target dependency:
.product(name: "LogicProMCPKit", package: "logic-pro-mcp")
```

<!-- release-notes:begin 3.23.0 -->
## What changed in 3.23.0

Compared with v3.22.1. The full per-change list, with every stated limit, is in [CHANGELOG.md](CHANGELOG.md).

Verified on: Logic Pro 13.0 (7801), macOS 26.3 (25D125), release qualification of the tagged build on one Mac. Not verified: Logic Pro 12.x and earlier; control of Logic Pro in Apple Creator Studio; other macOS versions, including macOS 27.

### Tracks and sessions

- Sends, inputs, outputs and plug-in slots work in Italian, Portuguese and Traditional Chinese, where Logic has no Quick Help.
- Switch projects without restarting the server.
- On Logic 13, `inspect_session`, track sorting, MIDI export and note reading can use the full track list even with rows offscreen or no Hide button.
- `inspect_session` shows each track it could match to a Mixer strip and explains each missing match (#965, #971).
- `audit` and `cleanup_plan` no longer count empty Mackie channels as extra tracks (#2005).
- A mute in `saga_execute` now works like a mute sent on its own.
- Sort by the names shown in track headers with `sort_verified` and `criterion: "track_name"`.
- With several tracks selected, you can change the level, pan, mute, solo, automation mode, sends, output or plug-ins of just the track you named, even after Undo.
- If you keep a modifier key held down, the assistant stops the change before Logic can apply it to every track.
- After you undo a region edit, you can select its track even if the Inspector already shows it (#2008).
- If a command times out with a menu open, it won’t choose a menu item later.
- Cancel `set_automation` before Logic chooses a mode to leave it unchanged.
- With the Browser open, use a unique track name to select or rename a track (#1939).
- `select` checks names against the current track headers.
- You can arm one track, mute, solo or work with a stack while the Mixer is hidden.
- After a failed Mackie Control selection, you can select a track again without getting stuck on the old bank (#2004).
- `stack` can read and fold stacks even when Logic hasn’t drawn every Mixer strip.
- `delete` and `duplicate` check the selected track before acting and report what changed.
- Deleting an expanded stack also deletes its members and lists them.
- Track creation checks the track list after a press, so an error from Logic won’t trigger a second track (#1991).
- `set_instrument` selects the patch in Logic 13’s Browser and checks the result even on a track you renamed.
- `toggle_view` uses the Library button on Logic 13 (#2000).
- Breaking change — `scan_library` reads patch files on disk only.
- `list_library` reads up to 200 Browser rows and restores focus.
- With the Browser open, track commands such as mute, solo and arm skip the patch list.
- A track search that runs out of time reports a timeout instead of saying the track is missing (#1967).

### MIDI, regions and chords

- MIDI imports and project audits now warn about tracks that may bounce silently in all ten Logic languages.
- Numbered GM Device tracks are recognized as external MIDI even when Logic translates their names.
- MIDI export and note reading work in German.
- `quantize` works in French.
- `write_chord` sets the root and bass in Japanese and Chinese, where Logic separates them with another comma (#1697).
- Chord reads and edits now recognize translated positions in groups and stop if the beat is unclear.
- `record_sequence`, MIDI export, chords and exact positions work in Japanese and Simplified Chinese.
- Import your own drum pattern with `logic_midi import_file`.
- `import_file` and `record_sequence` can confirm a MIDI import even when the new regions are outside the visible part of the project (#1697).
- `export_track_midi` and `read_track_notes` wait for the first export folder and check the finished MIDI file even if the Save panel closes late (#2003).
- A tooltip under the pointer no longer counts as another window during MIDI export (#2007).
- `read_selected_region_events` can show events from one selected region even when other regions are offscreen.
- `record_sequence` moves a single-channel take to `target_track` without replacing the clipboard.
- After moving a take, `record_sequence` removes the empty track it created if it can identify it safely.
- Start an empty one-bar MIDI region on a software instrument track with `create_region`.
- To change a region’s name, give `rename_region` permission with `replace_existing: true`.
- Quantize selected regions in Logic 13 with `quantize`.
- `write_chord` places a chord on any beat.
- You can replace a later chord in a group after scrolling horizontally.
- Cut, copy, paste, delete, split, join and select all use Logic’s Edit menu and check the regions afterwards.
- Undo and redo check what changed.
- `duplicate` uses Edit > Repeat > Once even when the Tracks area lacked focus.
- `bounce_in_place` and `normalize` use the settings shown in Logic’s panel.

### Editing a saved project

- Preview renames, colours, moves and stacks with `organize_plan` and a project path.
- Choose an exact order, override a track’s type, name or colour, or skip steps.
- Library patches and Session Player regions take priority over track names.
- The plan cleans up copy labels and numbers duplicates.
- Folder stacks no longer need a spare strip.
- Choose `stack_type: "summing"` in the plan or `stack: "summing"` in `track_stack` to route members through a free bus to an Aux (#1688).
- Route tracks to a bus that feeds an Aux.
- You can add an instrument track even if a later instrument already uses the next number.
- Session repair finds the channel by the track name shown in the Mixer.
- `offline_read` lists volume, pan, mute, solo and plug-in automation by bar and tick.
- Add, change, delete or clear track automation points with `offline_edit`.
- Raise or lower a whole lane, a range or every section with the same marker name.
- Plug-in automation follows its insert when you add or remove another plug-in in a project saved in another language.
- Filter MIDI notes by bar, pitch or velocity.
- Delete a tempo event with `offline_edit`.
- Read and edit Flex Pitch by note, bar range or pitch.
- Move, resize, split or merge Flex Pitch notes.

### Mixer and plug-ins

- An offscreen Send no longer reports a default bypass setting as its actual state.
- Adding the first send to a track is confirmed on every track.
- Bypassing a Channel EQ is confirmed in French, Spanish, Portuguese and Chinese.
- Read and change a send’s Pre or Post mode and remove a send in all ten Logic languages.
- Breaking change — Track, master and send levels now use `level_db`, including in `logic://tracks` and `logic://mixer`.
- Faders and send knobs are checked against Logic’s display.
- Pan moves to the nearest of Logic’s 128 steps (#1988).
- `get_output_verified` no longer refuses a correct reading now and then because Logic’s menu was still closing (#2017).
- Show the Master strip to use `set_master_volume`.
- Breaking change — `insert_plugin`, `remove_plugin` and `set_output_verified` use the track number in `logic://tracks`.
- Preview the exact bus before approving a send or output with `ensure_aux_bus_verified`.
- Keep the receipt for `remove_aux_bus_verified`.
- Bus commands work with a narrow or hidden Mixer and restore its view (#967).
- Check a plug-in’s side chain with `get_side_chain_verified`.
- An occupied insert slot returns `slot_occupied` without replacing its plug-in.
- A failed insert can undo only a matching plug-in insertion.
- `insert_verified` leaves your plug-in windows open and uses the slot menu in every Logic language.
- Breaking change — Use `logic_plugins set_param_verified`.
- With OSC, use `get_parameters_verified` to compare plug-in settings with a previous read.
- `undo_parameters_verified` restores the group while skipping settings you have changed since.
- Set Compressor controls in dB, milliseconds and ratios over OSC.
- You can turn off Auto Release and Auto Gain on every Compressor circuit, even as the first change over a new OSC connection (#1998).
- `recommend_compressor` suggests settings from a recording and explains them.
- Plug-in changes use OSC to check the track, insert and parameter.
- OSC can list plug-ins and bypass inserts on strips with empty slots.
- OSC checks the original track selection after switching tracks to read a plug-in.
- Read and set Gain in dB over OSC (#1979).
- Set Channel EQ’s Low Shelf and High Shelf Q over OSC and see the value Logic kept (#1979).
- OSC refreshes plug-in values before using them, including on adjacent tracks with the same single-page plug-in.
- Insert bypass checks a remembered setting against the Mixer before acting (#1979).
- `osc_echo` puts values older than five seconds in `last_value` and leaves the current value empty (#1979).
- Re-enabling OSC keeps the connection and tells you when feedback is still pending (#1417).

### Markers, transport and views

- Delete a marker in Simplified Chinese (#1697).
- Create, rename, delete, list and go to markers in German, Spanish, Italian and Portuguese.
- `capture_markers` works with the List Editors open.
- Long Marker Lists scroll back to their original position after a read.
- On Logic 13, `create_marker` and `rename_marker` can write names while preserving marker notes.
- You can name one of several automatically named markers.
- `create_marker` checks for an existing marker.
- `goto_marker` checks current positions and lists candidates for an ambiguous name.
- `goto_position`, `goto_bar` and `goto_marker` can bring Logic forward to open Go To Position.
- After continuous rewind or fast forward, a small position error can trigger brief playback, a stop and another Go To.
- One-bar `rewind` and `fast_forward` report where the playhead landed.
- `set_tempo` accepts 5–990 BPM and uses the Tempo List for decimals.
- Play, stop, record and transport switches check the result before reporting success.
- `record` identifies the armed track through the count-in.
- `toggle_view` uses Logic’s buttons, including for the Mixer when tracks can’t be read.
- `set_zoom` changes the Tracks area even with an editor open.
- Views, zoom, pause, one-bar moves, Bounce in Place and Normalize no longer need key bindings.
- MIDI Key Commands setup lists four commands for inspection only.

### Projects and export

- French bounces now recognize playing times with a space before the colon.
- `bounce` and `export_run` work in French.
- `new` and `open` report when Logic has opened the requested project and identify it.
- Breaking change — Give `save`, `close` and `bounce` a `path` or `project_ref`.
- With unsaved changes, `close` and `quit` need `saving: "yes"` or `"no"`.
- Finish a bounce or export before saving, closing, quitting or opening a project.
- `offline_edit` closes only the project it opened.
- You can start an offline edit with Logic closed or with only Creator Studio installed (#1984).
- `doctor` identifies which edition is running.
- Idle project checks skip unavailable details without repeatedly launching `osascript` (#1903).
- Save As, bounce and stem export can confirm a destination beside a folder containing thousands of files.
- `save_as` and export commands act only on their own panels.
- `bounce`, `export_run` and `export_resume` check the destination in Logic’s own panels for the requested project, even when another project is in front.
- For mix bounces, `export_plan`, `export_run` and `export_resume` accept `bit_depth`, `sample_rate` and `range`.
- Stem exports use Logic’s Export settings.
- A bounce can finish after the request times out.
- After a lost reply, retry the same bounce or export.
- The installer and release packages no longer include Python bounce scripts.

### Working alongside Logic

- `import_file` no longer reports a missing Automation permission when macOS’s System Events helper was only not running.
- If your client quits while the server is still starting, the server no longer opens MIDI ports or channels after it began to shut down.
- Clicks are blocked if another window covers the target.
- Commands close their own menus and panels.
- Commands recognise menu titles with nonbreaking spaces, including German titles.
- If Logic answers slowly, Play, Record, Save and Close won’t be sent a second time through another control.
- With PostEvent denied, simulated clicks and keystrokes remain blocked.

### Song rebuild

- Bar lines can follow pickups, tempo changes, 3/4, 6/8 and changes of metre.
- See how the recording supports each supplied note.
- Note fitting uses hold and release times from each stem and the Sampler sounds used in the rebuild.
- Compare the mix, individual parts, versions without each part, silence and a version without notes from one revision (#1755).
- Change individual notes or a part’s instrument in a new revision.
- Resume bar-by-bar corrections and see which bars still miss the target.
- The report separates improvement from meeting the release criteria.

### Release checks

- Release reports distinguish observed command results from passed tests and check the summary against the release tag (#1586, #284, #816).

Known limits in 3.23.0:

- Loading a patch that is already selected in the Library onto another track is still unresolved (#2000).
- Without permission to post keyboard events, mute and solo can return `post_event_denied` if they need a shortcut (#1967).
- Most commands that use a Logic menu still finish after you cancel them.
- With the Mixer in the All view, tracks and returns get no `mix_` reference, so verified sends and outputs are refused.
- Flex Pitch edits need a region that Logic has already analysed with Flex Pitch and saved.
<!-- release-notes:end -->

## Known limitations

- Operations on the Logic 13.0 not-qualified list above have not been exercised end to end there.
- Logic 12.2+ does not accept the legacy Key Commands `.plist` import, so Key Commands mapped operations stay `unattended_unavailable`.
- `system.setup_arm_key` refuses for `it-IT`, `pt-BR` and `zh-TW` until their Key Commands spelling is proven.
- Logic Pro Creator Studio is in the qualification matrix but not yet qualified: its axes report `not_qualified` until a Creator Studio host runs qualification.

## Development

```bash
swift build
swift test --no-parallel
```

## Documentation

| Document | For |
|----------|-----|
| [docs/SETUP.md](docs/SETUP.md) | Install, permissions, Logic setup, doctor checks and remediations |
| [docs/API.md](docs/API.md) | All 10 tools, 19 resources, 12 templates, Honest Contract, verified apply-back |
| [docs/COMMAND-PARAMETERS.md](docs/COMMAND-PARAMETERS.md) | Parameters per command |
| [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md) | Symptoms and fixes |
| [docs/qualification/NOT_QUALIFIED_ON_LOGIC13.md](docs/qualification/NOT_QUALIFIED_ON_LOGIC13.md) | What the live gate does not qualify on Logic 13.0 |
| [CHANGELOG.md](CHANGELOG.md) | Per-release changes and limits |
| [SECURITY.md](SECURITY.md) | Installer trust model, vulnerability reporting |
| [CONTRIBUTING.md](CONTRIBUTING.md) | Contributing |

## License

MIT. See [LICENSE](LICENSE).
