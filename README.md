# Logic Pro MCP

A local [Model Context Protocol](https://modelcontextprotocol.io) server that lets an MCP client (Claude Code, Claude Desktop, Cursor, Codex, VS Code and others) drive Logic Pro on macOS: transport, tracks, mixer, MIDI, plug-ins, navigation, project lifecycle and audio-file analysis. It talks to the client over stdio, and every write is checked against what Logic reports back.

<p align="center">
  <a href="https://claude.com/contact-sales/claude-for-oss"><img src="https://img.shields.io/badge/Claude_for_Open_Source-Selected-D97757.svg?style=flat-square&logo=anthropic&logoColor=white" alt="Claude for Open Source — Selected" /></a>
  <img src="https://img.shields.io/badge/published_stable-v3.23.2-blue.svg?style=flat-square" />
</p>

<p align="center">
  <a href="docs/media/logic-pro-mcp-demo.mp4"><img src="docs/media/logic-pro-mcp-demo.gif" width="720" alt="Logic Pro MCP launch film: a real Claude Code session drives Logic Pro from plain-language requests, setting the tempo, panning and bringing in five parts, and every change shown is read back. Click for the full two minute film with sound." /></a>
  <br /><sub>A real Claude Code session, live on Logic Pro 13.0 with v3.19.0, at 1.0x. Click for the <a href="docs/media/logic-pro-mcp-demo.mp4">2 min film with sound</a>.</sub>
</p>

[Install](#install) · [Register a client](#register-with-an-mcp-client) · [Permissions](#permissions) · [Tools](#tools-and-operations) · [Safety model](#safety-model) · [What changed in 3.23.2](#what-changed-in-3232) · [Demo](docs/media/logic-pro-mcp-demo.mp4)

> ### 🏆 Selected for Anthropic's [Claude for Open Source](https://claude.com/contact-sales/claude-for-oss) program
> Logic Pro MCP has been **officially selected for Anthropic's Claude for Open Source program** — recognition from the makers of Claude that this project is open-source work worth supporting. This server is built with Claude, for Claude-powered agents — and is now officially supported by the program.

Found a bug? [Open an issue](https://github.com/MongLong0214/logic-pro-mcp/issues/new/choose). Want to fix it? [Open a pull request](https://github.com/MongLong0214/logic-pro-mcp/compare).

## At a Glance

| Item | Value |
|------|-------|
| Server version | 3.24.0 (`ServerConfig.serverVersion`), not yet published |
| Release state | **Current published stable**: [`v3.23.2`](https://github.com/MongLong0214/logic-pro-mcp/releases/tag/v3.23.2) (Homebrew, MCP registry, GitHub) |
| Logic Pro | Desktop Logic Pro (`com.apple.logic10`). The current version is declared once, in `AXLocalePolicy.currentLogicVersion`, and `LogicProSupport.latestValidatedLogicVersion` is derived from it (Logic 13.0 build 7801 is what `docs/canon/MANIFEST.json` pins today); the supported floor is 12.0.1 (`minimumSupportedLogicVersion`), best effort. Logic Pro Creator Studio (`com.apple.mobilelogic`) is supported; not yet qualified on a Creator Studio host (verification pending). We have no Creator Studio here: [help us test it](https://github.com/MongLong0214/logic-pro-mcp/issues/2048) |
| macOS | 14 or later (`Package.swift`: `.macOS(.v14)`) |
| Architecture | Release package is universal (`arm64` and `x86_64`, `LogicProMCP-macOS-universal.tar.gz`) |
| Source build | Swift 6 toolchain (`swift-tools-version: 6.0`) |
| Surface | All 10 tools, 19 resources, 12 templates; 164 registered operations |
| Read resources | 19 static resources: health, transport, Tempo List, tracks, mixer, markers, project info/audit/cleanup plan, MIDI ports, MCU state, library inventory, stock plugins and instruments, Session Players, workflow skills |
| Resource templates | 12 templates: operation catalog, per-track, region, mixer strip, plug-in and instrument lookup/search, Session Player, session plan, workflow lookup/search |

`v3.23.2` is the current published stable on Homebrew, the MCP registry and GitHub. The source is at 3.24.0, which is not published yet. The Formula and `server.json` name it, and the installer URLs below pin it. The 3.23.2 installer line is also in [docs/SETUP.md](docs/SETUP.md).

## Install

### Homebrew

```bash
brew tap MongLong0214/logic-pro-mcp https://github.com/MongLong0214/logic-pro-mcp
brew trust monglong0214/logic-pro-mcp   # Homebrew 6.0+ only
brew install logic-pro-mcp
```

The Formula pins the release tarball URL and its SHA256. Upgrade with `brew update && brew upgrade logic-pro-mcp`.

### MCP registry

`server.json` publishes this server's metadata as `io.github.MongLong0214/logic-pro-mcp`. The record names the published registry release (`v3.23.2`), the same release the Formula names. The record is metadata-only: it points at the Homebrew install above and the GitHub release, and does not install anything itself.

### Pinned shell installer

The installer is fail-closed: it refuses to run without an explicit `LOGIC_PRO_MCP_SHA256` archive pin. It verifies the downloaded `LogicProMCP-macOS-universal.tar.gz` archive before extraction. Copy the pin from the LogicProMCP-macOS-universal.tar.gz SHA256SUMS entry of the release:

```bash
curl -fsSL https://raw.githubusercontent.com/MongLong0214/logic-pro-mcp/v3.23.2/Scripts/install.sh -o install.sh
# inspect install.sh, then:
LOGIC_PRO_MCP_SHA256=<paste the SHA256SUMS entry for the universal archive> bash install.sh
```

To accept fetching the checksum from the same release as the archive, opt in explicitly:

```bash
LOGIC_PRO_MCP_ALLOW_SAME_ORIGIN=1 \
bash <(curl -fsSL https://raw.githubusercontent.com/MongLong0214/logic-pro-mcp/v3.23.2/Scripts/install.sh)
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

The live gate credits an operation only if the real handler ran, an independent readback was compared, and (for a write) the restore was read back. On Logic Pro 13.0.1 (build 7801.111.1), 125 of the 166 operations are **not** qualified; nothing on that list is reported as qualified. The list, with the reason for each, is [docs/qualification/NOT_QUALIFIED_ON_LOGIC13.md](docs/qualification/NOT_QUALIFIED_ON_LOGIC13.md), generated from [docs/qualification/not-qualified-logic13.json](docs/qualification/not-qualified-logic13.json).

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

<!-- release-notes:begin 3.23.2 -->
## What changed in 3.23.2

Compared with v3.23.1. The full per-change list, with every stated limit, is in [CHANGELOG.md](CHANGELOG.md).

Verified on: Logic Pro 13.0.1 (7801.111.1), macOS 26.3 (25D125), release qualification of the tagged build on one Mac. Not verified: Logic Pro 13.0 and earlier with this version; the ten interface languages on 13.0.1, whose last full run is that of 3.23.0 on 13.0; control of Logic Pro in Apple Creator Studio; other macOS versions, including macOS 27.

- Selecting and editing tracks works on Logic Pro 13.0.1.
- On Logic Pro 13 and later, `select` goes through the Mixer with or without a control surface, and answers `success: true` only after reading that exactly the requested track is selected.
- `mute`, `solo`, `arm` and `rename` compare every other visible track before and after the edit.
- `arm` refuses when another audio track is armed on the same input, because Logic would switch that one off.
- `select` works right after a project was opened, before anything has keyboard focus.
- The Controls item in the View menu of a plug-in window is found in Traditional Chinese on 13.0.1, where Logic renamed it.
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
