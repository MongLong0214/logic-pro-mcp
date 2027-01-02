# Logic Pro MCP

A local [Model Context Protocol](https://modelcontextprotocol.io) server that lets an MCP client (Claude Code, Claude Desktop, Cursor, Codex, VS Code and others) drive Logic Pro on macOS: transport, tracks, mixer, MIDI, plug-ins, navigation, project lifecycle and audio-file analysis. It talks to the client over stdio, and every write is checked against what Logic reports back.

<p align="center">
  <a href="https://claude.com/contact-sales/claude-for-oss"><img src="https://img.shields.io/badge/Claude_for_Open_Source-Selected-D97757.svg?style=flat-square&logo=anthropic&logoColor=white" alt="Claude for Open Source — Selected" /></a>
  <img src="https://img.shields.io/badge/published_stable-v3.24.0-blue.svg?style=flat-square" />
</p>

<p align="center">
  <a href="docs/media/logic-pro-mcp-demo.mp4"><img src="docs/media/logic-pro-mcp-demo.gif" width="720" alt="Logic Pro MCP launch film: a real Claude Code session drives Logic Pro from plain-language requests, setting the tempo, panning and bringing in five parts, and every change shown is read back. Click for the full two minute film with sound." /></a>
  <br /><sub>A real Claude Code session, live on Logic Pro 13.0 with v3.19.0, at 1.0x. Click for the <a href="docs/media/logic-pro-mcp-demo.mp4">2 min film with sound</a>.</sub>
</p>

[Install](#install) · [Register a client](#register-with-an-mcp-client) · [Permissions](#permissions) · [Tools](#tools-and-operations) · [Safety model](#safety-model) · [What changed in 3.24.0](#what-changed-in-3240) · [Demo](docs/media/logic-pro-mcp-demo.mp4)

> ### 🏆 Selected for Anthropic's [Claude for Open Source](https://claude.com/contact-sales/claude-for-oss) program
> Logic Pro MCP has been **officially selected for Anthropic's Claude for Open Source program** — recognition from the makers of Claude that this project is open-source work worth supporting. This server is built with Claude, for Claude-powered agents — and is now officially supported by the program.

Found a bug? [Open an issue](https://github.com/MongLong0214/logic-pro-mcp/issues/new/choose). Want to fix it? [Open a pull request](https://github.com/MongLong0214/logic-pro-mcp/compare).

## At a Glance

| Item | Value |
|------|-------|
| Server version | 3.25.0 (`ServerConfig.serverVersion`), not yet published |
| Release state | **Current published stable**: [`v3.24.0`](https://github.com/MongLong0214/logic-pro-mcp/releases/tag/v3.24.0) (Homebrew, MCP registry, GitHub) |
| Logic Pro | Desktop Logic Pro (`com.apple.logic10`). The current version is declared once, in `AXLocalePolicy.currentLogicVersion`, and `LogicProSupport.latestValidatedLogicVersion` is derived from it (Logic 13.0 build 7801 is what `docs/canon/MANIFEST.json` pins today); the supported floor is 12.0.1 (`minimumSupportedLogicVersion`), best effort. Logic Pro Creator Studio (`com.apple.mobilelogic`) is supported; not yet qualified on a Creator Studio host (verification pending). We have no Creator Studio here: [help us test it](https://github.com/MongLong0214/logic-pro-mcp/issues/2048) |
| macOS | 14 or later (`Package.swift`: `.macOS(.v14)`) |
| Architecture | Release package is universal (`arm64` and `x86_64`, `LogicProMCP-macOS-universal.tar.gz`) |
| Source build | Swift 6 toolchain (`swift-tools-version: 6.0`) |
| Surface | All 10 tools, 19 resources, 12 templates; 167 registered operations |
| Read resources | 19 static resources: health, transport, Tempo List, tracks, mixer, markers, project info/audit/cleanup plan, MIDI ports, MCU state, library inventory, stock plugins and instruments, Session Players, workflow skills |
| Resource templates | 12 templates: operation catalog, per-track, region, mixer strip, plug-in and instrument lookup/search, Session Player, session plan, workflow lookup/search |

`v3.24.0` is the current published stable on Homebrew, the MCP registry and GitHub. The source is at 3.25.0, which is not published yet. The Formula and `server.json` name it, and the installer URLs below pin it. The 3.24.0 installer line is also in [docs/SETUP.md](docs/SETUP.md).

## Install

### Homebrew

```bash
brew tap MongLong0214/logic-pro-mcp https://github.com/MongLong0214/logic-pro-mcp
brew trust monglong0214/logic-pro-mcp   # Homebrew 6.0+ only
brew install logic-pro-mcp
```

The Formula pins the release tarball URL and its SHA256. Upgrade with `brew update && brew upgrade logic-pro-mcp`.

### MCP registry

`server.json` publishes this server's metadata as `io.github.MongLong0214/logic-pro-mcp`. The record names the published registry release (`v3.24.0`), the same release the Formula names. The record is metadata-only: it points at the Homebrew install above and the GitHub release, and does not install anything itself.

### Pinned shell installer

The installer is fail-closed: it refuses to run without an explicit `LOGIC_PRO_MCP_SHA256` archive pin. It verifies the downloaded `LogicProMCP-macOS-universal.tar.gz` archive before extraction. Copy the pin from the LogicProMCP-macOS-universal.tar.gz SHA256SUMS entry of the release:

```bash
curl -fsSL https://raw.githubusercontent.com/MongLong0214/logic-pro-mcp/v3.24.0/Scripts/install.sh -o install.sh
# inspect install.sh, then:
LOGIC_PRO_MCP_SHA256=<paste the SHA256SUMS entry for the universal archive> bash install.sh
```

To accept fetching the checksum from the same release as the archive, opt in explicitly:

```bash
LOGIC_PRO_MCP_ALLOW_SAME_ORIGIN=1 \
bash <(curl -fsSL https://raw.githubusercontent.com/MongLong0214/logic-pro-mcp/v3.24.0/Scripts/install.sh)
```

By default the installer also registers the server with Claude Code and fails if the `claude` CLI is missing; set `LOGIC_PRO_MCP_REGISTER_CLAUDE=0` to skip that. See [SECURITY.md](SECURITY.md#installer-trust-model) for the trust tiers.

### Verify the downloaded release

From v3.25.0 on, GitHub attests each of the seven files of a release: a certificate from [Sigstore](https://www.sigstore.dev), kept outside the release, says which workflow of this repository published the file, for which tag and from which commit. Set `VERSION` to the release tag (including the `v`) and check the files with the [GitHub CLI](https://cli.github.com), signed in to any account:

```bash
work=$(mktemp -d)
gh release download "$VERSION" --repo MongLong0214/logic-pro-mcp --dir "$work/assets"
for file in "$work"/assets/*; do
  gh attestation verify "$file" --repo MongLong0214/logic-pro-mcp \
    --signer-workflow MongLong0214/logic-pro-mcp/.github/workflows/release.yml \
    --source-ref "refs/tags/$VERSION" || echo "NOT VERIFIED: $file"
done
```

A file that was changed, or that came from somewhere else, is reported as `NOT VERIFIED`. So is every file of a release before v3.25.0: those have no attestations.

What was tested on Logic Pro is in the release's `QUALIFICATION-SUMMARY.json` ([latest](https://github.com/MongLong0214/logic-pro-mcp/releases/latest/download/QUALIFICATION-SUMMARY.json)). To check it against the tag and the packages, use a checkout that contains the tag:

```bash
TAG_OBJECT=$(git rev-parse "refs/tags/$VERSION")
git --no-replace-objects cat-file tag "$TAG_OBJECT" > "$work/tag"
python3 Scripts/release-verify-candidate.py public --version "$VERSION" \
  --tag-object "$TAG_OBJECT" --tag-file "$work/tag" --directory "$work/assets"
```

It checks the files against the digest in the tag, compares the executable inside each package with the standalone download, and prints what the release does and does not claim. It runs no downloaded code. For a release without attestations, take `TAG_OBJECT` from a source you trust instead of from the checkout.

Neither check proves a live test result: those runs are made on the maintainer's Mac. What they cover is in [docs/qualification/SCOPE.md](docs/qualification/SCOPE.md).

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

Claude Desktop can start the same configured server twice (chat and Code/Cowork). Since #1568 only one process reserves the virtual MIDI port group (CoreMIDI, MCU, Key Commands, Scripter); the other keeps its MIDI channels degraded rather than taking a subset of the ports. MIDI endpoints are also created only when a route first needs them, so `logic_system health` reports those channels unavailable until then. After the owner exits, the next MIDI command tries to acquire the ports again. Refused commands are never queued or replayed. Checking health does not start any ports. No Logic or permission change is needed. Details: [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md#duplicate-server-launches-and-midi-ownership).

## Permissions

Grant these to the process macOS evaluates for the server, the **TCC principal** that `logic_system permissions` or `LogicProMCP --check-permissions` names when run from your client (the client app, or the `LogicProMCP` binary itself when the client disclaims responsibility), in System Settings, Privacy & Security:

- **Accessibility** (on macOS 27.3 and later, **System & App Protection Override**; the Accessibility pane there cannot add the app. Confirmed by one user on 27.3.1, not by the maintainers)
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

In the app where the problem happened, ask **“Run `logic_system doctor`.”** It checks that app’s server, tells you what Logic answered and suggests one next step. Ask for `report=true` to get Markdown for a bug report. Review it before sharing. Nothing is sent automatically.

If the app cannot connect, use Terminal. Its permissions can differ from the app’s. The JSON output uses schema logic_pro_mcp_doctor.v6 and retains the v5 fields.

```bash
LogicProMCP doctor                 # first action
LogicProMCP doctor --report        # shareable Markdown
LogicProMCP doctor --verbose       # local details, may contain private information
LogicProMCP doctor --json          # machine contract
LogicProMCP doctor --strict        # exit codes: 0 ok, 1 failed, 2 manual_action_required, 3 degraded
LogicProMCP doctor --profile core --client claude-desktop
LogicProMCP doctor --check-updates # opt-in network lookup for a newer release
```

`--profile` is one of `core|mixer|keycmd|legacy-scripter|full`; `--client` is one of `claude-code|claude-desktop|cursor|vscode|codex|windsurf|zed|terminal|custom`. A check that could not run is reported `skipped` with a reason, never as a pass. Only non-pass checks with a concrete remediation are ordered into `fix_plan`; a failure without one is still shown in the `headline` as a terminal outcome. Illustrative output:

```jsonc
{
  "schema": "logic_pro_mcp_doctor.v6",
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
| `logic_tracks` | 23 | create (audio, instrument, drummer, external MIDI), select, rename, delete, duplicate, mute, solo, arm, input monitoring, track stacks, sort, automation, instrument, `record_sequence`, library scan and path resolution |
| `logic_mixer` | 20 | volume, pan, master volume, plug-in insert/remove/parameter, verified output, input-bus and Send routing |
| `logic_plugins` | 12 | verified inventory, host parameter manifest, verified parameter read/write, insert bypass, Channel EQ, parameter-change planning |
| `logic_midi` | 21 | notes, chords, CC, program change, pitch bend, aftertouch, SysEx, MMC, sequence playback, file import, track export, note reads, virtual ports |
| `logic_edit` | 20 | undo, redo, cut, copy, paste, delete, select all, split, join, quantize, region tempo, bounce in place, normalize, duplicate, region rename |
| `logic_navigate` | 9 | go to bar or marker, marker capture/create/rename/delete, zoom, view toggle |
| `logic_project` | 23 | new, open, save, save as, close, launch, quit, regions, session inspection and repair, audit, cleanup, guarded export plan/run/resume |
| `logic_audio` | 5 | read-only audio-file analysis, spectrum, EQ recommendation, spectrum comparison |
| `logic_system` | 17 | health, permissions, cache refresh, traces, support bundle, help, open-dialog read and answer, Saga preflight/execute/status/cancel, key-command and control-surface setup |

Resources and templates are listed in [docs/API.md](docs/API.md) (all 10 tools, 19 resources, 12 templates, the Honest Contract and verified apply-back).

### Live qualification on Logic Pro 13.0.1

The live gate credits an operation only if the real handler ran, an independent readback was compared, and (for a write) the restore was read back. On Logic Pro 13.0.1 (build 7801.111.1), 126 of the 167 operations are **not** qualified; nothing on that list is reported as qualified. The list, with the reason for each, is [docs/qualification/NOT_QUALIFIED_ON_LOGIC13.md](docs/qualification/NOT_QUALIFIED_ON_LOGIC13.md), generated from [docs/qualification/not-qualified-logic13.json](docs/qualification/not-qualified-logic13.json).

The native gate and recipe runner check the 41 operations outside the list. Qualification requires passing evidence for the binary under test. New recipe promotions require matching evidence from all ten languages on the same binary and fixture. A parser refusal alone earns no credit. Evidence from earlier Logic versions does not carry over to 13.0.1.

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

Of the 378 labels, one has a measurement on the declared build in each of English, Korean and German. Earlier observations remain tied to their recorded builds. Track rename limits were measured in all ten locales (#1831). The roadmap ([docs/roadmap/README.md](docs/roadmap/README.md)) tracks per-feature locale campaigns.

## Troubleshooting

Start with `LogicProMCP doctor` and `LogicProMCP --check-permissions`, then see [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md). The items that most often apply:

- **Permissions look granted but fail.** Grants belong to the TCC principal that the permission report names: the client app, or the exact LogicProMCP binary when the client disclaims responsibility. After an upgrade or rebuild, remove only entries for binaries no client launches any more, then grant the measured principal again.
- **Homebrew refuses the tap.** Homebrew 6.0+ needs `brew trust monglong0214/logic-pro-mcp`.
- **MIDI channels degraded or ports missing.** Usually a second server launch holds the port group; after it exits, send a new MIDI command to retry.
- **Health says Logic is not ready.** Logic needs to be running with a project open, no blocking dialog, and not sitting at the project chooser.
- **Key Commands or Scripter operations report `unattended_unavailable`.** Expected: their Logic-side setup cannot be confirmed programmatically.

## Using LogicProMCP as a library

The package exposes the `LogicProMCP` target as the library product `LogicProMCPKit` (since v3.17.0); you `import LogicProMCP`. Almost all of the module is `internal`; the public surface is small (the plug-in preset inspector, the plug-in instance identity census and the Library inventory data model).

```swift
.package(url: "https://github.com/MongLong0214/logic-pro-mcp", from: "3.17.0"),
// target dependency:
.product(name: "LogicProMCPKit", package: "logic-pro-mcp")
```

<!-- release-notes:begin 3.24.0 -->
## What changed in 3.24.0

Compared with v3.23.2. The full per-change list, with every stated limit, is in [CHANGELOG.md](CHANGELOG.md).

Verified on: Logic Pro 13.0.1 (7801.111.1), macOS 26.3 (25D125), release qualification of the tagged build on one Mac. Not verified: Logic Pro 12.x and earlier; control of Logic Pro in Apple Creator Studio; other macOS versions, including macOS 27.

### Tracks and sessions

- `system health` no longer reports an open document while Logic is not running.
- `mute`, `solo` and `arm` work right after a project was opened on Logic 13.
- `arm` works without `setup_arm_key`: it posts the key that Logic has assigned to the command (Control-R as shipped, or your own), and none when there is none.
- `set_color_verified` colours the track also while regions are selected.
- `select` waits longer for a Logic that shows the new selection late, instead of answering that the track is not selected (#1967).
- `setup_arm_key` works on Logic 13 whichever track was selected before, and leaves a key that is already assigned as it is.
- `transport toggle_autopunch` finds the button in the control bar of Logic Pro 13.0.1.
- Mixer All view keeps the track-to-strip matches it can prove, including tracks with the same name, instead of dropping them when some labels are ambiguous.
- An input, send or output menu that is interrupted is closed again.
- `organize_plan` keeps the names of tracks it could not classify.
- `organize_plan` accepts a named `color` in a `target_ref` override (#970).
- With an open project and `steps: ["name"]`, `organize_plan` makes a repair plan for 2 to 128 name changes.
- `apply_session_repair` can create a new Aux return when you approve it by name, then checks routing and the receiving strip.
- `instrument_component` reports a plug-in’s manufacturer and component codes when Logic gives them.
- Track-stack creation and folder flattening no longer fail when Logic redraws headers while the Mixer is open.
- Approved session repairs with many tracks finish on Logic Pro 13.0.1: colors, names, order and stacks are each checked against the rows that were approved, also when Logic redraws the track list in between.
- The saved color check says which part of the project differs instead of only refusing, and no longer counts a session number that Logic changes on every open (#970, #1688).

### Mixer, routing and plug-ins

- `set_param_verified` writes `dry`, `wet`, `predelay`, `decay_time`, `size`, `density` and `distance` of ChromaVerb, and `dry`, `wet`, `feedback`, `low_cut`, `high_cut`, `flutter_rate` and `flutter_intensity` of Tape Delay, in whole steps of Logic's own slider.
- Sends to bus 10 and above are read.
- `set_send_level_verified` no longer leaves a Send at -∞ when it is raised from a low level, for example from -35 to -12 dB.
- `set_send_level_verified` works on a strip with several Sends, and `logic://mixer` gives the level of each of them.
- `set_send_mode_verified` and `set_send_output_verified` (another destination, or `no_send` to remove it) work on one of several Sends of a strip.
- `set_send_output_verified` confirms a Send that is moved to or from a bus which another Send of the strip uses at the same level.
- A Send change on the selected track no longer answers State B, with the hint that the retired source did not renew, after the change was made.
- After a click on a strip that Logic then draws again, `inspect_session` and Mixer commands find the strips again.
- A Send in the bottom slot, below empty ones, is read at its own slot, so its level and mode can be changed.
- Known limit: `ensure_aux_bus_verified` refuses a new Aux with `routing_dependency_unknown`, before it writes, when the session has more strips than the Mixer window shows at once.
- Known limit: the first Send change right after a project was opened can be right and still be answered State B.
- Send, input and output changes with many tracks no longer answer that the Mixer could not be put back when macOS shows scroll bars only while scrolling.
- `insert_plugin` accepts every stock effect under the short name its slot shows, such as `Loudness` for Loudness Meter.
- `remove_plugin` confirms the removal of the last plug-in on a strip that shows no empty slot below it.
- `apply_parameters_verified` and `undo_parameters_verified` report a changed track selection in `observed_track_selection`.
- `set_input_bus_verified` no longer answers State B when one reading fails while Logic draws the strips again after the change (#291).
- A Send that was removed and created again is read.
- A parameter write no longer refuses now and then with `window_identity_unresolved` because one read failed while Logic redrew the plug-in window.
- Send, input, output and side-chain changes check that the receiving strip is still the one you named.
- A duplicate plug-in’s editor is opened again if Logic consumed the first press without opening a window.
- `set_eq_band_verified` and `get_channel_eq_state_verified` work while another application is in front.
- `set_eq_band_verified` reports a changed track selection in `observed_track_selection`, as `set_param_verified` already does (#1906).
- Reading the Mixer’s view modes no longer brings Logic to the front when the Mixer is narrow (#1906).
- Send, input, output and side-chain commands work when keyboard focus is in the Inspector or in the empty Tracks area (#291).
- `set_output_verified` works with a physical output such as `Output 3-4` on Logic Pro 13.0.1.
- Cancelling an approved session repair undoes its output or send change also in large projects, where the Mixer and the track list are in a different order (#291).
- `set_side_chain_verified` reads its source from the checked menu entry.
- Inserting or removing a plug-in is confirmed also in a large project that was just opened, while strips outside the visible Mixer have not been drawn yet.
- A command is no longer refused as “Logic is not in front” when macOS gives no answer about the running application for a moment (#1688).
- `inspect_session` with `scope: "selection"` finds the strip of the selected track also when keyboard focus is on the Mixer, and when Logic draws a strip at the edge of the view during the reading (#291).
- Creating a track stack is faster in large projects: with 30 tracks the server read the track list for about 30 seconds while the dialog was open (#1688).
- `insert_verified` can add a plug-in when every insert row of the strip is in use.
- `set_param_verified` and `apply_parameters_verified` need the whole measured page for Compressor or Channel EQ.
- `apply_parameters_verified` takes the audio command’s `changes` and `recommendation` objects.
- Cancelling a verified parameter change or its undo now stops it.
- Mackie Control: `set_param_verified` with `"unit":"mcu_raw_ax_value"` writes one Channel EQ band (`param: "peak_1_gain"`) one slider step at a time.
- Mackie Control writes confirm the strip first instead of trusting bank zero.
- Native Instruments Raum 1.3.7 only (AU 66311, one build): `get_host_parameter_manifest` with `expected_build_fingerprint` reads the Mix value.

### MIDI, regions and chords

- `export_track_midi`, `read_track_notes` and other commands that export MIDI save in the folder the panel stands in, under a name of their own, and move the file from there.
- Read the notes of one selected MIDI region from the Event List with `logic_midi read_selected_region_events` in a saved, clean 4/4 project.
- `record_sequence` and other commands that open a menu look for its entry again for up to a second when Logic does not show it at once, before anything is pressed (#302).
- Undo of a note edit works on Logic Pro 13.0.1 and leaves the note selection as it was (#303).
- `quantize` works in Korean and Japanese.
- `read_selected_region_events`, `read_region_events` and `transform_region` recognise the notes of the Event List in all ten languages of Logic.
- These three commands look again for up to a second when Logic is still laying the window out, for example right after a zoom.
- `logic_edit quantize` works while the Event List is open, and a menu that opens late is closed again instead of staying open in front of Logic.
- `logic_midi read_region_events` compares a region with a `record_sequence` result (`sequence_ref`) and returns `sequence_comparison`.
- Chord replacement stops when Logic’s position units cannot be read.
- `logic_edit split` can split one selected MIDI region at the playhead without the keyboard.
- `create_marker` with a name confirms the marker.

### Automation and tempo

- `set_tempo` works in a French Logic, whose Tempo List writes `120,0000` and puts a nonbreaking space in the names of its digit sliders.
- `logic_project set_tempo_event` changes one existing Tempo List event to a new BPM, decimals included.
- Tempo List is found even when the Tracks window also shows the Event List.
- A verified batch of `automation_change`, `automation_delete` and `automation_trim` returns `inverse_edits` in reverse order.

### Projects, export and bounce

- The server answers a client that sends `initialize` again on the same connection, as some remote tunnels do, instead of refusing it with “Server is already initialized”.
- `save_as` finds the project when Logic saves it into a folder of its own, as `<name>/<name>.logicx`.
- `doctor` says that LogicProMCP is not registered when the Claude Desktop config has no `mcpServers` section, instead of saying that the config could not be read.
- A command stops with `ax_unresponsive` when Logic leaves two requests in a row unanswered, before anything is written.
- The permission report names the Codex desktop app (`com.openai.codex`, installed as `ChatGPT.app`) instead of `another application`, and `--check-permissions` no longer says that Logic Pro is not running when macOS only gave no answer about it.
- With a subscription on `logic://project/info`, `close` and `save` without a path keep acting on the project you last opened or read.
- If the Go to Folder step of an export fails, the server does not retry it, and Return is not sent to another window (#2001).
- Cancelling `logic_project bounce` before it reaches Save now stops it, closes the Bounce window and writes no file.
- `set_output_verified` returns its inverse also when Logic drew the channel strip again after the change (#291).
- An inverse of a routing change can be used after an inspection made Logic draw the strips again; it is refused when the order of the strips changed (#291).
- `ensure_aux_bus_verified` and the other commands on a Mixer menu close the menu with Escape when it stays open after being cancelled, as on macOS 27.2.1 with Creator Studio; before, the preview of a new Aux stopped there.
- `ensure_aux_bus_verified` finds the Aux that Logic made when it stands outside the visible part of the Mixer.
- `set_instrument` works on Logic Pro 13.0.1 when the Browser shows All or is sorted by relevance, the default.
- `get_parameters_verified` reads every page also when all insert slots Logic has reported are in use (#955).
- Reading routing menus is faster: a press that opens a menu no longer waits for Logic's late answer (#291).
- Mackie Control: one step of `mcu_raw_ax_value` is one step of the slider again, and the answer says when Logic scrolled the Mixer (#862).
- MIDI notes of a selected region are complete on Logic Pro 13.0.1 (#302).
- `set_color_verified` opens the Color window on Logic Pro 13.0.1, which has it under View only (#970).
- Writes are refused while Logic’s Go To Position window is open on Logic 13.
- `goto_position` moves the playhead while another application is in front, one checked step at a time, and Logic stays behind (#1906).

### Plug-ins, Flex Pitch and offline editing

- `offline_read` reports `flex_analysis_status` for each audio region, with `flex_partial_reason` for `absent` and `partial`.
- Saved Flex edits work with the project closed.
- Flex Pitch shift verification: open the saved project in Logic with the region selected and Flex Pitch visible, read it with `offline_read` and use the returned `note_ref` in an `offline_edit` copy.
- `dominant_peak` can return an `isolatedTone` reading with the pitch before and after and `deltaSemitones`.
- Offline WAV import recovers from a partial first read, and sequential Flex edits keep working.
- Offline projects: plug-in automation on unnamed sequences, mixer flags and names of summing-stack returns are written correctly.
- A third send, send-slot numbers and Aux returns for unused buses are written correctly in offline projects (#1906).

### Audio analysis

- `logic_audio analyze_file` measures loudness: a new `loudness` object gives integrated LUFS, loudness range and true peak per ITU-R BS.1770-4 / EBU R128.
- An audio file with a NaN or infinite sample no longer reports -120 dBFS.

### Documentation

- Logic 13 Korean and English interface flows are generated from one shared definition and listed in `docs/ui-flows.json` (#1921).
- The README counts 164 registered operations.

### For contributors

- Old tickets, requirement documents and design records are gone from `docs/`.
- Qualification checks are stricter.
- Release verification rejects unsigned qualification evidence from 3.24 on (#816).
- New live probes cover #1999, #2000, #2001, #1588, #1723, #884, #1906, #302, #305, #1921 and the song-rebuild scripts.
- Raum and menu-cancel test controls are left out of release builds.
<!-- release-notes:end -->

## Known limitations

- Operations on the Logic 13.0 not-qualified list above still need qualification evidence.
- Logic 12.2+ does not accept the legacy Key Commands `.plist` import, so Key Commands mapped operations stay `unattended_unavailable`.
- `system.setup_arm_key` refuses for `it-IT`, `pt-BR` and `zh-TW` until their Key Commands spelling is proven.
- Logic Pro Creator Studio is in the qualification matrix but not yet qualified: its axes report `not_qualified` until a Creator Studio host runs qualification. If you have it, a 20-minute test run helps: [#2048](https://github.com/MongLong0214/logic-pro-mcp/issues/2048).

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
| [docs/qualification/SCOPE.md](docs/qualification/SCOPE.md) | What the release check covers, what it does not, and who vouches for it |
| [docs/qualification/NOT_QUALIFIED_ON_LOGIC13.md](docs/qualification/NOT_QUALIFIED_ON_LOGIC13.md) | What the live gate does not qualify on Logic 13.0 |
| [CHANGELOG.md](CHANGELOG.md) | Per-release changes and limits |
| [SECURITY.md](SECURITY.md) | Installer trust model, vulnerability reporting |
| [CONTRIBUTING.md](CONTRIBUTING.md) | Contributing |

## License

MIT. See [LICENSE](LICENSE).
