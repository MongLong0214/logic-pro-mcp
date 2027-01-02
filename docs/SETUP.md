# Setup

Minimal install and Logic Pro integration guide for Logic Pro MCP v3.25.0.

## Requirements

- macOS 14+
- Logic Pro — **latest release prioritized (the release `AXLocalePolicy.currentLogicVersion` declares)**; works down to the 12.0.1 floor on a best-effort basis. Supported Mac variants: desktop **Logic Pro** (`com.apple.logic10`, `/Applications/Logic Pro.app`) and Apple Creator Studio **Logic Pro Creator Studio** (`com.apple.mobilelogic`, `/Applications/Logic Pro Creator Studio.app`). Both are in the release qualification matrix (`shipVariants = [.desktop, .creatorStudio]`); Creator Studio is **not yet qualified on any host** (its axes report `not_qualified`, tester verification pending). The two use different process names for System Events automation. Without `LOGIC_PRO_BUNDLE_ID` the server targets the frontmost Logic; failing that a running one, then an installed one, desktop first in both. `LogicProMCP doctor` reports the targeted variant in `logic.installation` (`variant`, `bundle_id`).
- Claude Code, Claude Desktop, Cursor, or another MCP client
- Homebrew, or Command Line Tools with Swift if building from source

## Install

Recommended:

```bash
brew tap MongLong0214/logic-pro-mcp https://github.com/MongLong0214/logic-pro-mcp
brew trust monglong0214/logic-pro-mcp   # Homebrew 6.0+ only
brew install logic-pro-mcp
```

Source build:

```bash
git clone https://github.com/MongLong0214/logic-pro-mcp.git
cd logic-pro-mcp
swift build -c release
```

Pinned shell installer:

```bash
curl -fsSL https://raw.githubusercontent.com/MongLong0214/logic-pro-mcp/v3.25.0/Scripts/install.sh -o install.sh
# inspect install.sh, then copy the archive pin from the v3.25.0 release:
LOGIC_PRO_MCP_SHA256=<sha256 for LogicProMCP-macOS-universal.tar.gz entry> bash install.sh
```

The installer trust model is in [SECURITY.md](../SECURITY.md#installer-trust-model).

## Register MCP Client

Claude Code:

```bash
claude mcp add --scope user logic-pro -- LogicProMCP
```

Source build:

```bash
claude mcp add --scope user logic-pro -- /absolute/path/to/.build/release/LogicProMCP
```

### Claude Desktop

Install either way:

- **Bundle:** open `LogicProMCP.mcpb` from the release assets in Claude Desktop and choose Install. Claude unpacks it to `~/Library/Application Support/Claude/Claude Extensions/local.mcpb.monglong0214.logic-pro-mcp/`.
- **Config:** add `"logic-pro": {"command": "/opt/homebrew/bin/LogicProMCP"}` under `mcpServers` in `~/Library/Application Support/Claude/claude_desktop_config.json` (absolute path), then restart Claude Desktop.

Claude Desktop starts servers through its `disclaimer` helper, so macOS evaluates the `LogicProMCP` binary itself, not Claude: the Accessibility and Automation entries must be for `LogicProMCP`. With Logic Pro open, run `LogicProMCP --request-permissions` once (for the bundle, the `server/LogicProMCP` inside the folder above). It re-launches itself the same way Claude does, shows the real prompts, and prints what was granted. `LogicProMCP doctor --client claude-desktop` recognises either install.

Release binaries are signed with the project certificate under the fixed identifier `com.monglong0214.logic-pro-mcp`, so with the `.mcpb` install (same folder on update) the grants carry over to later releases. macOS also records a command-line tool's grant with its path, and Homebrew installs each version in its own `Cellar` folder, so with the config path grant again after each `brew upgrade`. The first signed release is the exception: a grant made for an earlier, ad-hoc-signed binary is tied to that build, so grant once more after installing it. A source build is ad-hoc signed and needs a new grant after each rebuild.

Do not point Claude Desktop at a binary downloaded with a web browser: it is quarantined, and macOS blocks a quarantined binary that is not notarized. Homebrew and the `.mcpb` install leave no quarantine attribute.

### Multiple server launches

A new session stays idle through initialization, pings, listings and prompts. The first valid tool call, resource read or subscription starts the poller, Accessibility channels and any enabled OSC surface. MIDI endpoints still open when a command needs them. The first request can take longer while Logic connects. If another program has reserved Logic for exclusive use, the server waits up to 15 seconds, then reports that nothing was sent. Retry in the same session after the reservation ends.

Claude Desktop can launch the same configured MCP server separately for chat and Code/Cowork. Only one process reserves the virtual MIDI port group (CoreMIDI, MCU, Key Commands and Scripter); other processes keep MIDI channels degraded instead of taking a subset of the ports. Check `logic_system health` for ownership failures. After the owner exits, the next MIDI command tries to acquire the ports again. Refused commands are never queued or replayed. Checking health does not start any ports. Normal CoreMIDI startup/census failures can still degrade the owner. No additional Logic control surface or permission change is needed to resolve a duplicate launch. See [Troubleshooting](TROUBLESHOOTING.md#duplicate-server-launches-and-midi-ownership).

## macOS Permissions

Open **System Settings -> Privacy & Security**:

Grant **Accessibility** and **Automation** (to **Logic Pro** and to **System Events**) to one process: the **TCC principal** that `logic_system permissions`, called from the affected client, or `LogicProMCP --check-permissions` run the way that client runs it, names. It is the client app when the client lets the server inherit responsibility, and the LogicProMCP binary itself when the client disclaims it, so do not assume it is the launcher. Read the label from the client, keep entries that are already granted, add or enable the entry for that principal, and verify from the same client. The steps, including how to confirm locally that a `LogicProMCP` process was started by the affected client, and when to stop, are in [Troubleshooting](TROUBLESHOOTING.md#which-process-needs-the-permission).

If you use **Logic Pro Creator Studio** (`com.apple.mobilelogic`), the same principal needs: **Accessibility**, **Automation → Logic Pro Creator Studio**, **Automation → System Events**, and PostEvent. macOS treats Creator Studio and desktop Logic Pro (`com.apple.logic10`) as distinct apps, so a grant for one does not cover the other. The server addresses Logic by bundle ID (`application id "com.apple.mobilelogic"`, and in System Events the process whose `bundle identifier` matches), never by display name, so with both installed only the selected variant is controlled.

`--check-permissions` and doctor readiness cover Accessibility, Automation for Logic Pro, Automation for System Events, and trusted PostEvent access. PostEvent is reported separately because CGEvent fallback paths need it; whether the Accessibility switch also covers it is not measured on macOS 27, so read the PostEvent line. The `TCC principal:` line names the process the results were measured for. Behaviour on macOS 27 is reported by users and has not been reproduced by the maintainers. See [Troubleshooting](TROUBLESHOOTING.md#which-process-needs-the-permission).

On macOS 27.3 and later, Apple's release notes say the permission that lets an app control other apps moved to **System & App Protection Override**; the Accessibility pane is now for assistive apps, has no **+**, and may not list your principal. Under System & App Protection Override, set the principal's entry for Logic Pro to **Always**, then quit and reopen the principal. Confirmed by one user on 27.3.1, not by the maintainers. With the entry for Logic Pro alone, Logic's export window looks empty to the server, so exporting tracks or stems stops there; it was readable once the same app was allowed to control all apps, and nothing else was changed (measured by a user on 27.3.1, #2048). PostEvent was granted on that Mac too, and not granted on two others where the app may control single apps, Logic Pro among them; that the setting is the reason is not proved. That permission also covers every program the principal starts, so give it only if you need the export.

Verify:

```bash
LogicProMCP --check-permissions
LogicProMCP doctor
```

In the affected client, ask the assistant to run `logic_system permissions {request: true}`. This asks macOS for Automation access to Logic Pro and System Events only where it has never asked. If a question stays open, answer it and run `logic_system permissions` again. The doctor and the plain permissions command never ask.

`LogicProMCP --request-permissions` shows the prompts instead of only reading the state. It asks as `LogicProMCP` itself (the Claude Desktop case); for a client that lends its own grants, grant that client instead.

### Forcing a Logic Pro variant

Without an override the server targets the frontmost Logic; failing that a running one, then an installed one, desktop first in both, so a frontmost or only-running Creator Studio becomes the target. To pin the desktop variant when both are installed:

```bash
LOGIC_PRO_BUNDLE_ID=com.apple.logic10 LogicProMCP
```

Valid values: `com.apple.logic10` (desktop) and `com.apple.mobilelogic` (Creator Studio). On a machine where Creator Studio is the only Logic installed, no override is needed: `LogicProMCP doctor` passes `logic.installation` with `variant: creator_studio`.

## Logic Pro Setup

### MCU Control Surface

Required for MCU-backed mixer control. Until this is done Logic DISCARDS every MCU message the
server sends, and `system health` still reports the MCU channel ready — that flag is set by any
inbound traffic rather than by a handshake, so a missing control surface looks like a working one
until an operation fails with `channels_exhausted`.

The server can do it for you, once per machine:

```
logic_system { "command": "setup_control_surface", "params": { "consent": "true" } }
```

It refuses without `consent` because it writes to your Logic configuration. It declines rather than
replaces if some OTHER control surface is already installed, and it reports success only after Logic
has actually sent MCU feedback back — the port fields reading the right name is not proof.

The binding lives in Logic's configuration, not in the server: it survives the server stopping and
starting, so this is one-time rather than per-session.

Expected health after registration:

```json
{ "connected": true, "registered_as_device": true, "feedback_stale": false }
```

### MIDI Key Commands

Logic 12.2+ does not reliably import the legacy `.plist`. The check command can inspect
the fixed transport and editing catalog through Logic's Key Commands window:

```
logic_system { "command": "setup_midi_key_commands", "params": { "consent": "true", "mode": "check" } }
```

It refuses before validation without the exact string `consent: "true"`, because even checking opens
and searches Logic's UI. Check mode never presses Learn, sends a controller message, or writes Logic
configuration. A visible matching assignment remains `source_unverified`: Logic's assignment column
does not identify which MIDI port supplied it, so the command does not mark the binding or channel
ready. Missing, conflicting, ambiguous, provisional, and unreadable rows remain separate outcomes.
Close any existing Key Commands window before starting. The check opens its own window,
searches each command in the current interface language and closes the window. Use
`inspections` for the per-operation results.

To assign only Toggle Metronome Click, first obtain permission to change Logic’s persistent MIDI configuration.
Disconnect other MIDI controllers and check that channel 16, controller 98 is free. Keep Logic in front
and avoid other input during Learn.

```
logic_system { "command": "setup_midi_key_commands", "params": { "consent": "true", "mode": "apply" } }
```

The server refuses an occupied row and never approves reassignment. A successful label check remains
source-unverified and does not enable background execution. If setup stops, check the assignment and
turn off Learn before retrying. Recording and playback are separate checks.

For an optional MIDI-only Split in English Logic, obtain consent to persist channel 16 CC 35, make
sure it is unused and disconnect other controllers. Start the server with
`LOGIC_PRO_MCP_MIDI_SPLIT_PROJECT=/absolute/path/Session.logicx` using the exact path of your copy.
Apply verifies Metronome first, then learns Split in the same session. Check inspects all six rows.
Both calls may bring Logic forward. Split requires a readable, unchanged preset identity.

```
logic_system { "command": "setup_midi_key_commands", "params": { "consent": "true", "mode": "apply" } }
logic_system { "command": "setup_midi_key_commands", "params": { "consent": "true", "mode": "check" } }
```

Learn and check leave the project untouched. The first requested MIDI split is the functional test
and edits the project. Use a copy. Show hidden tracks, expand stacks and zoom out until both
Tracks scrollbars are disabled. Focus the Tracks group, select one whole-bar MIDI region and
stop at a whole bar inside it with all four position fields displayed. Call `logic_edit split`
with no parameters. An existing label, a restart or a saved history
entry cannot authorize this edit. After a failed send or uncertain outcome, inspect the arrangement
and assignment before retrying. Setup leaves assignments in Logic and never replaces an existing CC.

The Key Commands channel in health and the keycmd/full doctor check
(`channels.keycmd_reference.recorded_binding_count` in the check evidence) count historical
bindings from `~/Library/Application Support/LogicProMCP/midi-key-commands.json`.
Only the internal functional verification path records bindings. Public check mode leaves
the file untouched. A different port, command, channel, CC or value invalidates the match.
History is scoped to the running Logic application, its version and a SHA-256 digest of its
saved KeyCommands table. A changed preset, unavailable identity or missing record counts as zero.
Only the digest is stored for the preset. A saved record never enables routing.

No tool command needs such a binding, and views, zoom, pause, one bar back and forward, bounce in place and
normalize send no key either (#1516). They act on Logic's own controls: the buttons of the control bar and the
Tracks toolbar, the zoom sliders, the bar number of the position display, menu items, and SHIFT + PLAY on the
Mackie Control surface for pause. `edit.quantize` uses the Region inspector's Accessibility grid pop-up. Show the inspector
and select the intended regions. Q and MIDI Learn are not fallbacks: they apply Logic's current
grid rather than carrying the requested value. An unreadable selection aggregate or incomplete
region census is refused without opening the pop-up; live availability of this stricter path
and all-locale qualification remain unverified.

Most normal tool calls route through Accessibility, AppleScript, MCU, CoreMIDI, or CGEvent. Raw
MIDI bypass calls may still use the virtual port when its transport is ready; mapped Logic commands
do not route through this unverified path.

### Scripter

The bundled file is retained as a legacy reference. Verified plugin apply-back uses `logic_plugins`
instead. Because insert setup and parameter outcomes have no programmatic readback, the Scripter
mapped channel reports `unattended_unavailable`; a stored operator assertion cannot make it ready.

## Verify

```bash
LogicProMCP doctor --json
swift test --filter VersionConsistencyTests
```

From your MCP client:

> Check Logic Pro MCP health and list ready channels.

Fully configured hosts should show Accessibility, AppleScript, CoreMIDI, MCU, MIDIKeyCommands, Scripter, and CGEvent as available. Skipping Key Commands or Scripter is valid when you do not need those paths.

<a id="setup-doctor"></a>
## Doctor (`logic_pro_mcp_doctor.v6`)

Ask the assistant that had trouble to call `logic_system` with `{"command":"doctor"}`. For an issue, use `{"command":"doctor","params":{"report":true}}`. The server checks its own permissions and identifies the app macOS checks. The command line measures its own launch context. Selecting a client cannot transfer its permissions.

The doctor reads the current layout without opening a project, changing focus, typing, or requesting access. A readable playback button proves a read. It cannot prove that playback, fader moves or renaming will succeed. A slow reply is timed separately from two consecutive unanswered requests. A closed Mixer or a skipped read gives no evidence about the controls inside it.

Review the Markdown before sharing. It contains fixed client labels, validated versions, permission states and observations. The final line is a prefilled issue address. The doctor never opens it. Only use the Markdown for sharing because local JSON and verbose evidence can include private paths and window information.

User registrations cover Claude Code, Claude Desktop including its extension, Codex CLI and desktop, Cursor, VS Code’s default profile, Windsurf and Zed. Project overrides, unusual TOML and unresolved commands may be unchecked. An old server may still hold the MIDI ports after a binary replacement. Quit and reopen the client named in the diagnosis.

```bash
LogicProMCP doctor [--json|--report] [--profile core|mixer|keycmd|legacy-scripter|full] [--client claude-code|claude-desktop|cursor|vscode|codex|windsurf|zed|terminal|custom] [--strict] [--check-updates] [--verbose|--quiet]
```

Flags:

| Flag | Effect |
|------|--------|
| (none) | Measured app, first cause, next action and readable controls. |
| `--report` | Markdown and a prefilled issue link. |
| `--verbose` | Adds each check's evidence and `duration_ms`. |
| `--quiet` | Same concise diagnosis without the check list. |
| `--json` | Machine report. Identical bytes regardless of `--verbose`/`--quiet`/color. |
| `--profile core\|mixer\|keycmd\|legacy-scripter\|full` | Selects the intent-aware readiness profile. Omit to infer the core profile from launch context; legacy manual-channel records never expand it. |
| `--client claude-code\|claude-desktop\|cursor\|vscode\|codex\|windsurf\|zed\|terminal\|custom` | Selects the MCP client profile for registration checks. Omit to infer from launch context/config. |
| `--check-updates` | Opt-in: adds an `updates.latest_release` check (unauthenticated GitHub releases read). The default run never touches the network. |
| `--strict` | Scripted exit codes: `ok=0`, `failed=1`, `manual_action_required=2`, `degraded=3`. |

Color and unicode symbols are emitted only when stdout is a TTY and `NO_COLOR` is unset; otherwise output is plain ASCII (`[pass]`-style), so pipes and CI logs stay clean.

The `v6` report adds `snapshot` with the first diagnosis, copies, permissions and timed observations. It keeps the v5 fields and exit codes, including an outcome headline for scripts that read the original check list. The `v5` report retains all `v4` fields. It changes one operation-readiness enum value: `capabilities.<id>.operations[].readiness` now emits `prerequisite_unavailable` instead of `manual_setup_required` when a route has no autonomous prerequisite-acquisition path. This is a semantic enum migration, so strict-enum consumers must accept the v5 token before decoding v5 reports. Older v1/v2/v3 field subsets still decode because their fields and values are unchanged. Consumers should prefix-match `logic_pro_mcp_doctor.`, then dispatch on the parsed version for enum migrations. Default exit code is unchanged: `failed` → 1, otherwise 0.

Strict exit codes `2` and `3` are doctor status codes, not usage errors, and intentionally sit below the `sysexits.h` 64-78 range. Required capability-gap skips still degrade to code `3`; optional skips such as an absent non-selected client config remain counted as skipped but do not degrade the aggregate status. For a boolean gate, test non-zero; for routing, branch on the exact code. With `set -e`, capture the code before branching:

```bash
set +e
LogicProMCP doctor --strict --json > doctor.json
rc=$?
set -e

case "$rc" in
  0) echo "doctor ok" ;;
  1) echo "doctor failed"; exit 1 ;;
  2) echo "manual action required"; exit 1 ;;
  3) echo "doctor degraded"; exit 1 ;;
  *) echo "unexpected doctor exit: $rc"; exit "$rc" ;;
esac
```

Consumer compatibility notes:

| Consumer type | Upgrade note |
|---------------|--------------|
| Strict v4 operation-readiness enums | Add `prerequisite_unavailable`, remove assumptions that `manual_setup_required` asks a person to act, and select that decoder for `logic_pro_mcp_doctor.v6`. |
| Exact 13-check arrays | Switch to ID-based lookup; Doctor v4 emits 26 base checks and 27 with `--check-updates`. |
| Strict schema validators | Allow additive top-level `fix_plan`, profile/client/capability fields, per-check `optional` / `blocked_by` / `skip_reason`, and timing. |
| Skipped-count alarms | Expect a higher baseline; v4 reports diagnostic-capability gaps instead of hiding them. Optional skips do not imply degraded status. |
| UIs unaware of `fix_plan` | Continue rendering checks normally; `fix_plan` only orders the next actions. |
| Readiness dashboards | Prefer `capabilities.<id>.status` for profile-aware readiness over hand-rolled check groups. |

`fix_plan` contains only non-pass checks that have a concrete remediation. Terminal and unresolved checks without a concrete remediation are excluded from that action list but remain visible in `headline` and `checks`. A `fail` without remediation uses `Terminal outcome`; a `warn` or `manual` result without remediation uses `Unresolved outcome`. `Next action` is reserved for a result whose remediation can actually be carried out.

## Doctor Remediation Anchors

These anchors are intentionally compact because `doctor --json` links to them.

<a id="doctor-binarypath"></a>
### `binary.path`
Reports whether the running process resolved its binary from `argv0` or PATH. An unresolved binary is a terminal unavailable state for this read-only inspection; doctor emits no mutation or retry request.

<a id="doctor-binaryexecutable"></a>
### `binary.executable`
Reports whether the resolved LogicProMCP binary is executable. A resolved binary without executable permission is a terminal unavailable state for this read-only inspection; doctor emits no mutation or retry request.

<a id="doctor-installsource"></a>
### `install.source`
Prefer the Homebrew install. For source builds, launch `.build/release/LogicProMCP` by absolute path.

<a id="doctor-installbinary-inventory"></a>
### `install.binary_inventory`
Reinstall or upgrade when a canonical installed binary has a stale static version. Homebrew installs use `brew upgrade logic-pro-mcp`; source builds use `git pull && swift build -c release`.

<a id="doctor-installshare-dir"></a>
### `install.share_dir`
When helper assets are missing, Homebrew installs use `brew reinstall logic-pro-mcp`; source builds restore the checkout and rebuild; release installs replace the pinned package. Unknown/custom installs should follow this section rather than a package-manager command.

<a id="doctor-releasequarantine"></a>
### `release.quarantine`
Reports the observed quarantine state of the resolved LogicProMCP binary. A present quarantine attribute is a terminal unavailable state for this read-only inspection; doctor emits no mutation or retry request.

<a id="doctor-mcpclaude-code-registration"></a>
### `mcp.claude_code_registration`
Reports whether the selected Claude Code client already has an exact LogicProMCP registration. Missing, partial, mismatched, or unreadable registration is a terminal unavailable state for this read-only run; doctor emits no command, config-edit, or retry request.

<a id="doctor-mcpregistration-target"></a>
### `mcp.registration_target`
Reports whether the selected registration target resolves to a present regular executable. When a share directory is configured, doctor checks that it exists; when the installed version is readable, doctor compares it with the running version. A detected invalid target, missing configured share directory, or readable version mismatch is a terminal unavailable state for this read-only run; doctor emits no remediation action or continuation.

<a id="doctor-mcpclaude-desktop-registration"></a>
### `mcp.claude_desktop_registration`
This check is skipped when Claude Desktop is not the selected client. When Claude Desktop is selected, an absent, unreadable, partial, mismatched, or missing registration is a terminal unavailable state; doctor emits no config-edit or retry request.

<a id="doctor-permissionsaccessibility"></a>
### `permissions.accessibility`
Reports the current Accessibility authorization of the measured TCC principal, which the permission report names (the client app or the LogicProMCP binary itself). A non-pass result is a terminal observation for this unattended run; doctor emits no remediation for this check.

<a id="doctor-permissionsautomation-logic-pro"></a>
### `permissions.automation_logic_pro`
Reports the responsible process's current Automation authorization for Logic Pro. Denied, consent-required, and unverifiable results are terminal observations for this unattended run and carry no remediation.

<a id="doctor-permissionsautomation-system-events"></a>
### `permissions.automation_system_events`
Reports the responsible process's current Automation authorization for **System Events**. This is a separate TCC target from Logic Pro automation and is required by MIDI import / tempo-dialog / project-state paths (#188). Denied, consent-required, and unverifiable results are terminal observations for this unattended run and carry no remediation.

<a id="doctor-permissionspost-event-access"></a>
### `permissions.post_event_access`
Reports whether the measured TCC principal can use the native PostEvent path required by CGEvent operations. When measured, the summary names the principal, and `tcc_principal` / `tcc_principal_is_self` record it. A non-pass result is a terminal observation for this unattended run; doctor emits no remediation for this check.

<a id="doctor-permissionslaunch-context"></a>
### `permissions.launch_context`
Identifies which responsible process the permission observations describe. `launch_context` is the client found in the parent chain; `tcc_principal` is the responsible process macOS actually evaluates, measured for this process. When `tcc_principal_is_self` is `true` (Claude Desktop launches), grants held by the launching app do not apply. Unknown context remains an informational observation and does not create a continuation action.

<a id="doctor-permissionstcc-cross-context"></a>
### `permissions.tcc_cross_context`
Retained for older consumers as intentionally skipped. The doctor no longer reads historical permission databases.

<a id="doctor-systemmacos-version"></a>
### `system.macos_version`
Logic Pro MCP requires macOS 14 or newer. A detected version below that floor is a terminal unavailable state: the check reports the measured version without requesting an upgrade or adding a continuation to `fix_plan`. An unreadable OS version remains a skipped diagnostic.

<a id="doctor-updateslatest-release"></a>
### `updates.latest_release`
Shown only with `doctor --check-updates`. If a newer release exists, Homebrew installs use `brew upgrade logic-pro-mcp`, source builds pull and rebuild, and release installs replace the pinned asset. Unknown/custom installs receive this docs link instead of a package-manager command. A `skipped` status means the check could not reach the release source (offline / unavailable) — it never blocks.

<a id="doctor-logicapplication-state"></a>
### `logic.application_state`
When Logic answers with an empty window list, open a project to measure the controls. A stopped app, a window on another desktop, and a request that received no reply are separate observations.

<a id="doctor-logicinstallation"></a>
### `logic.installation`
No supported Logic Pro installation (desktop or Creator Studio) is a terminal unavailable state. The check names the edition the server targets, without requesting an installation or adding an action to `fix_plan`. An existing bundle whose version cannot be read remains a skipped diagnostic.

<a id="doctor-logicversion-support"></a>
### `logic.version_support`
A detected Logic Pro version below the 12.0.1 support floor is a terminal unavailable state: the check preserves the measured version without requesting a version change or adding a continuation to `fix_plan`. Logic Pro 13.0.1 is the latest validated target; other versions at or above the floor remain informational warnings.

<a id="doctor-logicblocking-dialog"></a>
### `logic.blocking_dialog`
A measured blocking modal is a terminal unavailable state for this read-only check. The diagnostic
retains bounded dialog identity but suppresses the observed dismissal instruction and exposes no
operator action in `fix_plan`.

<a id="doctor-logicresponsiveness"></a>
### `logic.responsiveness`
Warns, with the fix, when the two usual causes of "every live operation times out at 25 s" are measured. If Logic's window is not on screen on the current Space, move Logic to the same desktop as the app running the server (a window on another desktop or in full screen reads as no window). If Logic's CPU stays above about 85% over a 200 ms sample, its main thread is saturated and AX calls stall: with Logic 13 the usual cause is the open Browser panel, so close it. The same causes appear as `likely_causes` on an `operation_timeout` reply. The check reads the process CPU and the window list only; it never touches Logic's AX tree.

<a id="doctor-channelsmanual-validation"></a>
### `channels.manual_validation`
Required send-only mapped channels terminate as unavailable because setup and outcome readback are
not programmatically verified. Legacy assertion/skip records do not qualify readiness and no
operator action appears in `fix_plan`.

<a id="doctor-channelskeycmd-reference"></a>
### `channels.keycmd_reference`
The bundled mapping may be present as a reference, but its presence or absence cannot qualify
mapped Logic execution. A missing reference is reported without a staging command.

<a id="doctor-channelsmcu-wiring-hint"></a>
### `channels.mcu_wiring_hint`
The doctor passes this check only when the controller-assignment data confirms the LogicProMCP MCU
port. A missing reference or unreadable assignment file is a terminal unsuccessful outcome for the
full profile: MCU-only operations remain unavailable, no setup is inferred, and no operator action is
placed in `fix_plan`.

<a id="doctor-dependenciesclick-fallback"></a>
### `dependencies.click_fallback`
The server's only synthetic-click path is the native CGEvent post. When PostEvent access is denied,
this check is a terminal unsuccessful outcome and adds no operator action to `fix_plan`. The external
`cliclick` fallback remains retired; a present tool is reported as informational evidence only and
cannot turn the check into a pass.

## Lifecycle Anchors

`LogicProMCP lifecycle <install|update|uninstall> [--json]` prints a read-only lifecycle plan and exits without starting the server — e.g. `LogicProMCP lifecycle install --json`. (The bare `LogicProMCP install --dry-run --json` form produces the same plan.) A bare action without `--dry-run` does not write or redirect a person to another command: it exits non-zero with a terminal outcome, and `--json` emits a `logic_pro_mcp_lifecycle_terminal.v1` receipt with zero human-dependent transitions and zero human-intervention requests. These anchors are stable remediation targets.

<a id="lifecycle-binaryinstall"></a>
### `binary.install`
Install using Homebrew or the pinned release installer.

<a id="lifecycle-binaryupdate"></a>
### `binary.update`
Use `brew update && brew upgrade logic-pro-mcp`, or reinstall from the target release.

<a id="lifecycle-binaryremove"></a>
### `binary.remove`
Use `brew uninstall logic-pro-mcp`, or remove the manually installed binary.

<a id="lifecycle-mcpregister"></a>
### `mcp.register`
The installer owns requested Claude registration. A missing CLI or failed registration terminates
the installer unsuccessfully without a manual fallback.

<a id="lifecycle-mcpunregister"></a>
### `mcp.unregister`
Remove the `logic-pro` server entry from your MCP client config.

<a id="lifecycle-keycmdsstage"></a>
### `keycmds.stage`
The bundled key command asset is reference-only and cannot qualify mapped Logic execution.

<a id="lifecycle-keycmdsremove"></a>
### `keycmds.remove`
The filesystem reference can be removed automatically; Logic-side binding state is not claimed.

<a id="lifecycle-scripterinsert"></a>
### `scripter.insert`
Scripter insert setup is `unattended_unavailable`; the lifecycle plan exposes no operator action.

<a id="lifecycle-scripterremove"></a>
### `scripter.remove`
Scripter removal cannot be programmatically verified and remains an explicit terminal residual.

<a id="lifecycle-launchagentinstall"></a>
### `launch_agent.install`
Install a launch agent only when your MCP client requires one; normal stdio use does not.

<a id="lifecycle-launchagentremove"></a>
### `launch_agent.remove`
The source-checkout uninstaller probes the exact current-user service
`gui/$UID/com.logicpro.mcp`, boots out only that service, verifies its absence with a bounded
readback, removes only `~/Library/LaunchAgents/com.logicpro.mcp.plist`, and verifies the path is
absent. It terminates before deleting the binary or plist when service ownership or removal cannot
be established; it never uses process-wide termination. The current release archive and Homebrew
pkgshare do not ship `uninstall.sh` with its required `install-common.sh`, so installed-distribution
uninstall ownership remains unavailable.

<a id="lifecycle-approvalsremove"></a>
### `approvals.remove`
The uninstaller removes the legacy compatibility-record store and its `.lock` sidecar. Removing or
recreating these records does not change unattended readiness.

## Community

Stuck on setup? Join the official Logic Pro MCP Discord for real-time help: [https://discord.gg/4M3s79DBzz](https://discord.gg/4M3s79DBzz). For reproducible bugs, open a [GitHub Issue](https://github.com/MongLong0214/logic-pro-mcp/issues).
