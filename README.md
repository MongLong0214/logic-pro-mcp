# Logic Pro MCP

A local [Model Context Protocol](https://modelcontextprotocol.io) server that lets an MCP client (Claude Code, Claude Desktop, Cursor, Codex, VS Code and others) drive Logic Pro on macOS: transport, tracks, mixer, MIDI, plug-ins, navigation, project lifecycle and audio-file analysis. It talks to the client over stdio, and every write is checked against what Logic reports back.

<p align="center">
  <a href="https://claude.com/contact-sales/claude-for-oss"><img src="https://img.shields.io/badge/Claude_for_Open_Source-Selected-D97757.svg?style=flat-square&logo=anthropic&logoColor=white" alt="Claude for Open Source — Selected" /></a>
  <img src="https://img.shields.io/badge/published_stable-v3.22.0-blue.svg?style=flat-square" />
</p>

<p align="center">
  <a href="docs/media/logic-pro-mcp-demo.mp4"><img src="docs/media/logic-pro-mcp-demo.gif" width="720" alt="Logic Pro MCP launch film: a real Claude Code session drives Logic Pro from plain-language requests, setting the tempo, panning and bringing in five parts, and every change shown is read back. Click for the full two minute film with sound." /></a>
  <br /><sub>A real Claude Code session, live on Logic Pro 13.0 with v3.19.0, at 1.0x. Click for the <a href="docs/media/logic-pro-mcp-demo.mp4">2 min film with sound</a>.</sub>
</p>

[Install](#install) · [Register a client](#register-with-an-mcp-client) · [Permissions](#permissions) · [Tools](#tools-and-operations) · [Safety model](#safety-model) · [What changed in 3.22.0](#what-changed-in-3220) · [Demo](docs/media/logic-pro-mcp-demo.mp4)

> ### 🏆 Selected for Anthropic's [Claude for Open Source](https://claude.com/contact-sales/claude-for-oss) program
> Logic Pro MCP has been **officially selected for Anthropic's Claude for Open Source program** — recognition from the makers of Claude that this project is open-source work worth supporting. This server is built with Claude, for Claude-powered agents — and is now officially supported by the program.

Found a bug? [Open an issue](https://github.com/MongLong0214/logic-pro-mcp/issues/new/choose). Want to fix it? [Open a pull request](https://github.com/MongLong0214/logic-pro-mcp/compare).

## At a Glance

| Item | Value |
|------|-------|
| Server version | 3.22.1 (`ServerConfig.serverVersion`), not yet published |
| Release state | **Current published stable**: [`v3.22.0`](https://github.com/MongLong0214/logic-pro-mcp/releases/tag/v3.22.0) (Homebrew, MCP registry, GitHub) |
| Logic Pro | Desktop Logic Pro (`com.apple.logic10`). The current version is declared once, in `AXLocalePolicy.currentLogicVersion`, and `LogicProSupport.latestValidatedLogicVersion` is derived from it (Logic 13.0 build 7801 is what `docs/canon/MANIFEST.json` pins today); the supported floor is 12.0.1 (`minimumSupportedLogicVersion`), best effort. Logic Pro Creator Studio (`com.apple.mobilelogic`) is supported; not yet qualified on a Creator Studio host (verification pending) |
| macOS | 14 or later (`Package.swift`: `.macOS(.v14)`) |
| Architecture | Release package is universal (`arm64` and `x86_64`, `LogicProMCP-macOS-universal.tar.gz`) |
| Source build | Swift 6 toolchain (`swift-tools-version: 6.0`) |
| Surface | All 10 tools, 19 resources, 12 templates; 147 registered operations |
| Read resources | 19 static resources: health, transport, Tempo List, tracks, mixer, markers, project info/audit/cleanup plan, MIDI ports, MCU state, library inventory, stock plugins and instruments, Session Players, workflow skills |
| Resource templates | 12 templates: operation catalog, per-track, region, mixer strip, plug-in and instrument lookup/search, Session Player, session plan, workflow lookup/search |

`v3.22.0` is the current published stable on Homebrew, the MCP registry and GitHub. The source is at 3.22.1, which is not published yet. The Formula and `server.json` name it, and the installer URLs below pin it. The 3.22.0 installer line is also in [docs/SETUP.md](docs/SETUP.md).

## Install

### Homebrew

```bash
brew tap MongLong0214/logic-pro-mcp https://github.com/MongLong0214/logic-pro-mcp
brew trust monglong0214/logic-pro-mcp   # Homebrew 6.0+ only
brew install logic-pro-mcp
```

The Formula pins the release tarball URL and its SHA256. Upgrade with `brew update && brew upgrade logic-pro-mcp`.

### MCP registry

`server.json` publishes this server's metadata as `io.github.MongLong0214/logic-pro-mcp`. The record names the published registry release (`v3.22.0`), the same release the Formula names. The record is metadata-only: it points at the Homebrew install above and the GitHub release, and does not install anything itself.

### Pinned shell installer

The installer is fail-closed: it refuses to run without an explicit `LOGIC_PRO_MCP_SHA256` archive pin. It verifies the downloaded `LogicProMCP-macOS-universal.tar.gz` archive before extraction. Copy the pin from the LogicProMCP-macOS-universal.tar.gz SHA256SUMS entry of the release:

```bash
curl -fsSL https://raw.githubusercontent.com/MongLong0214/logic-pro-mcp/v3.22.0/Scripts/install.sh -o install.sh
# inspect install.sh, then:
LOGIC_PRO_MCP_SHA256=<paste the SHA256SUMS entry for the universal archive> bash install.sh
```

To accept fetching the checksum from the same release as the archive, opt in explicitly:

```bash
LOGIC_PRO_MCP_ALLOW_SAME_ORIGIN=1 \
bash <(curl -fsSL https://raw.githubusercontent.com/MongLong0214/logic-pro-mcp/v3.22.0/Scripts/install.sh)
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

macOS grants belong to the principal, so run these from the client that will launch the server and see [Troubleshooting](docs/TROUBLESHOOTING.md#which-process-needs-the-permission). Creator Studio's Logic Pro is a distinct app to macOS and needs its own Automation grant. When both are installed the server prefers desktop; set `LOGIC_PRO_BUNDLE_ID` to pin one.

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

The live gate credits an operation only if the real handler ran, an independent readback was compared, and (for a write) the restore was read back. On Logic Pro 13.0 (build 7801), 130 of the 147 operations are **not** qualified; nothing on that list is reported as qualified. The list, with the reason for each, is [docs/qualification/NOT_QUALIFIED_ON_LOGIC13.md](docs/qualification/NOT_QUALIFIED_ON_LOGIC13.md), generated from [docs/qualification/not-qualified-logic13.json](docs/qualification/not-qualified-logic13.json).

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

<!-- release-notes:begin 3.22.0 -->
## What changed in 3.22.0

Compared with v3.21.0. The full per-change list, with every stated limit, is in [CHANGELOG.md](CHANGELOG.md).

Verified on: Logic Pro 13.0 (7801), macOS 26.3 (25D125), release qualification of the tagged build on one Mac. Not verified: Logic Pro 12.x and earlier; Logic Pro in Apple Creator Studio; other macOS versions.

What you can now do:

- `logic_edit write_chord` writes a chord (root, type, extensions, bass, e.g.
- `logic_project organize_plan` is a read-only dry run of renames, colors and moves for the arrangement (#1740, #1688).
- Read Compressor Input Gain, Output Gain and Limiter Threshold, and Tape Delay Delay Time and Tempo Sync, from occupied inserts (#1876, #1870).
- Read Space Designer, Stereo Delay and eight ChromaVerb parameters from occupied inserts; Mixer slots show the Space Designer and Stereo Delay labels (#1847, #1845, #1844).
- Inspect the Loop and region boundary MIDI command assignments, and guard metronome MIDI Learn with consent and exact row readback (#1874, #1848).
- Rebuild a song from stems in one command: stems to a scored Logic project (#1909).
- Transport, track and mixer writes go through MCU/AppleScript before AX, so they need no click and no focus (#1906 phase 1, #1907).
- MIDI edits are verified after reopening a synthetic Logic project (#1788).
- Read and edit a closed `.logicx` project without Logic: `logic_project offline_read` returns mixer channels (fader, pan, mute, solo), the constant tempo and MIDI regions with notes; `logic_project offline_edit` changes fader, pan, mute, solo, tempo, transpose and velocity in a new copy (or your own …
- Optional OSC control surface (opt-in via `logic_system setup_control_surface` with `surface: "osc"`) for Channel EQ bands, plug-in parameters and insert bypass; success is reported only when Logic echoes the value, otherwise the Accessibility path runs as before (#1911, #1906 phase 2).
- Song rebuild (#1749): frozen fixes and levers for the validation run: template-model release-tail calibration per build, physical playable pitch ranges for the A7 check, zero-note parts kept muted through the Logic project and qualification, and fader labels above unity (#1929).

Changed:

- Startup no longer exits when a channel or port fails to start; tools report the failure on each call.

Known limits in 3.22.0:

- `offline_read` and `offline_edit` are verified by their own tests and two Logic re-open round trips, not by the release's live qualification gate: the gate has no Logic-saved project to hand `offline_read`, so it records an unmet precondition, and `offline_edit` writes, which the gate leaves out …
- Song rebuild (#1749): passing the note-fit output folder straight to the rebuild refuses with `missing_midi_part` when a part was muted for having no transcribable notes; copy that part's MIDI from the front-end folder.

Fixes:

- Aux and bus routing rechecks ownership and the approved bus before reuse, creation, append, selection, cleanup and retry; routing proofs with missing bus return edges are refused (#1830, #1873, #1872, #1896).
- Plug-in insertion on a send is guarded on the receiving Mixer strip, and the Mixer census is validated before choosing output and Send probes (#1840, #1899).
- MIDI Event List reads keep exact timing, recheck the selected region and validate selected rows before paging and restoring selection (#1898, #1886).
- Controls read failures are preserved and only plug-in editors the server opened are closed (#1887, #955).
- Reused track headers are rejected on stack or name drift, and stack parent renames are isolated (#1841, #1885).
- A repeated sort criterion is refused as the inverse of a changed order (#1875).
- Locale readings are accepted only after the dialog owner and executable identity are verified; localized UI labels and ambiguous menu lookups are verified across ten languages (#1900, #1894, #1895).
- `save_as` never leaves the Save panel open (#1917, #1919).
- The owned project is verified before Tracks focus setup (#1836); third-party reads require existing Controls (#1779).

Internals:

- Contributor quick start and clearer PR-body guidance (#1916).
- Reuse a verified native Logic pass across CI attempts, run serial shards on the test-build runner, and land a single labeled PR without a batch (#1881, #1890, #1891, #1866, #1880).
- Coverage totals are checked against the instrumented product binary, and verifier self-tests are restored (#1882, #1883).
- Offline instrument checks: sampler instruments measured against held-out stem audio, and exported MIDI refined against aligned stems (#1888, #1879).

### Changed

- Startup no longer exits when a channel or port fails to start; tools report the failure on each call.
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
