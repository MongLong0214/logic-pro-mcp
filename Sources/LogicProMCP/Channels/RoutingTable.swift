import Foundation

// WS2 (enterprise refactor): the V2 routing-table literal, relocated verbatim
// out of ChannelRouter.swift. Same name / type / (internal) visibility — a pure
// move so the wire-facing route map is unchanged (golden-snapshot pinned;
// RoutingAuditInvariantTests + ChannelRouterTests read ChannelRouter.v2RoutingTable).
extension ChannelRouter {
    /// V2 routing table: MCU primary for mixer/transport/track state, MIDIKeyCommands for editing.
    /// PRD §4.3 + §4.3.1 contract changes.
    static let v2RoutingTable: [String: [ChannelID]] = [
        // Transport — #1906 phase 1: channels that need neither a click nor Logic frontmost go
        // first (AppleScript, MCU), AX control-bar click after them. Every play / stop / record
        // is still confirmed by TransportDispatcher's live transport readback, so a send-only
        // State B from any rung is never reported as done. On Creator Studio 12.3 MMC can return
        // a successful send-only State B while playback remains stopped; once a send-only
        // channel crosses the write boundary it cannot safely fall through, so the
        // AppleScript path goes before MMC.
        "transport.play":             [.appleScript, .mcu, .accessibility, .coreMIDI, .cgEvent],
        // Stop differs from Play/Record: in live 12.2 sessions the AX Play
        // checkbox can refuse to clear while playback is active, and MMC /
        // AppleScript "stop" can still leave transport running. The
        // spacebar-equivalent CGEvent path proved to be the first reliable
        // non-AX fallback, so prefer it before MIDI/AppleScript fallbacks and
        // let the dispatcher's live readback gate decide success. #1029: the
        // keystroke is now Apple's Stop (keypad 0), because Space is Play or
        // Stop and starts playback when transport is stopped; the keypad key
        // has not been driven live yet, so the proof above is Space's.
        // #1906 phase 1: the MCU Stop button goes first. It stops a wind with no focus
        // (#1692, live 2026-12-08) and needs no keyboard focus, which the CGEvent rung does;
        // the dispatcher's two-still-reads stop readback still decides success.
        "transport.stop":             [.mcu, .cgEvent, .accessibility, .coreMIDI, .appleScript],
        "transport.record":           [.mcu, .appleScript, .accessibility, .coreMIDI, .cgEvent],
        // #1029: CGEvent alone. Apple's Pause key (keypad Period) freezes the
        // playhead and leaves Play on; driven live in ko on 2026-09-27, it
        // paused at 120 and 60 BPM. No other rung pauses. The Accessibility
        // channel has no pause control and used to press Stop, which turns Play
        // off and clears Record, and Logic ignores MMC pause (#138). A rung that
        // cannot pause must not run, so when CGEvent refuses (Logic not
        // frontmost, events not trusted), pause returns that refusal and nothing
        // is sent.
        "transport.pause":            [.cgEvent],
        // #1029: internal, not a tool command. The play dispatcher sends it only to a paused
        // transport (Play on, playhead still), where the AX Play control already reads on and
        // would do nothing. Apple's Play key (keypad Enter) was measured to resume it.
        "transport.resume":           [.cgEvent],
        // #1092: CGEvent alone. Apple's Rewind and Forward keys (Comma, Period) move the playhead
        // one bar and stop. The MCU Rewind/Forward buttons and MMC REWIND/FAST FORWARD start a
        // shuttle that keeps winding after the reply: driven live in ko on 2026-10-03 from bar 9,
        // the MCU rung read 5, 2, -3 at 0.5, 1.5 and 3 s for rewind and 13, 16, 19 for forward.
        // Like pause, a rung that cannot step must not run.
        "transport.rewind":           [.cgEvent],
        "transport.fast_forward":     [.cgEvent],
        // #1692: the shuttle #1092 measured above, as its own named operation: the MCU Rewind /
        // Forward buttons, locale-free, winding until a stop. Not MMC: driven live on 2026-12-08 in
        // ko, en and de, MMC REWIND / FAST FORWARD left the playhead at 9.1 and 40.1 after 3 s.
        // MCU alone: a second rung would answer for a press the first one refused.
        "transport.rewind_continuous":       [.mcu],
        "transport.fast_forward_continuous": [.mcu],
        // #1692: internal, not a tool command. The stop for a wind the MCU buttons started is that
        // surface's Stop button: driven live in ko on 2026-12-08, the Stop key alone left an MCU
        // fast-forward running (15.4 then 16.2 bars 400 ms apart).
        "transport.stop_wind":               [.mcu],
        // #1906 phase 1: MCU first. The dispatcher reads cycle / metronome before the press and
        // again after it, and an MCU press is State A only when the reading flipped (#1516).
        "transport.toggle_cycle":     [.mcu, .accessibility, .midiKeyCommands, .cgEvent],
        // #1516: MCU Click toggled `Metronome Click` with TextEdit frontmost (ko, Logic 13, 2026-12-12);
        // CGEvent postToPid did not. MCU goes before CGEvent so the fallback does not take focus.
        "transport.toggle_metronome": [.mcu, .accessibility, .midiKeyCommands, .cgEvent],
        // AX only — MIDIKeyCommands / CGEvent can't convey the tempo value
        // (MCU set_tempo CC fires blindly, no shortcut actually sets value).
        // Router fallback just obscures the real AX error message.
        "transport.set_tempo":        [.accessibility],
        "transport.get_state":        [.accessibility],
        // Internal read (#1029 review, R-02): the tempo slider on its own, an error when it was not
        // read. transport.get_state cannot say so, because its tempo keeps the model's 120 default.
        // Pause and play size their stillness gap from this.
        "transport.get_tempo":        [.accessibility],
        // #1906 WP1: MCU first. It sends MMC locates on the CoreMIDI output and reads the landing on
        // the MCU time display (Beats mode for bar.beat.div.tick, SMPTE mode for HH:MM:SS:FF), State A
        // only on an exact display match. Cold / other-mode display, a moving playhead, Logic not
        // following MMC, or no exact landing is a non-terminal refusal, so the AX Go To Position
        // path runs as before. navigate.goto_bar and goto_marker reach Logic through this row.
        "transport.goto_position":    [.mcu, .accessibility, .coreMIDI, .cgEvent],
        "transport.set_cycle_range":  [.accessibility],
        "transport.toggle_count_in":  [.accessibility, .midiKeyCommands, .cgEvent],
        "transport.toggle_autopunch": [.accessibility],
        "transport.capture_recording":[.midiKeyCommands, .cgEvent],

        // Track state reading
        "track.get_tracks":           [.accessibility],
        "track.get_selected":         [.accessibility],

        // Track mutation — MCU for mute/solo/arm/select, KeyCmd for creation
        // #1906 phase 1: MCU Select first; the MCU handler reads the selected track before and
        // after the press and refuses, sending nothing, when it cannot, so AX takes over.
        "track.select":               [.mcu, .accessibility],
        "track.create_audio":         [.accessibility, .midiKeyCommands, .cgEvent],
        "track.create_instrument":    [.accessibility, .midiKeyCommands, .cgEvent],
        "track.create_drummer":       [.accessibility, .midiKeyCommands, .cgEvent],
        "track.create_external_midi": [.accessibility, .midiKeyCommands, .cgEvent],
        // AX first: clicks "Track > 트랙 삭제" menu item directly. CGEvent
        // fallback uses Cmd+Delete which actually deletes regions (not tracks)
        // in Logic 12 — leaving it as last-resort only for environments where
        // the menu path AX query fails. #1029: Apple's U.S. preset lists
        // Command-Delete as Delete Track; the region reading above predates
        // that join and was not re-measured.
        "track.delete":               [.accessibility, .midiKeyCommands, .cgEvent],
        "track.rename":               [.accessibility],
        // #448: menu-only structural reorder. The Accessibility channel reads
        // the full order before and after the measured menu action; no fallback
        // may substitute a different reorder semantics.
        "track.sort_verified":        [.accessibility],
        // #1687: stack read/create/flatten/members, Mixer + Track menu only, every write read back.
        "track.stack":                [.accessibility],
        // #1906 phase 1: MCU first, AX after it. The MCU Mute / Solo / Rec buttons TOGGLE on a
        // press, so the MCU handler reads the same track-header state the AX rung reads,
        // presses only when it differs, confirms by reading again, and with no reading (or an
        // unproven strip binding) sends nothing and refuses non-terminally so the router walks
        // on to AX (#1020, #862).
        "track.set_mute":             [.mcu, .accessibility, .cgEvent],
        "track.set_solo":             [.mcu, .accessibility, .cgEvent],
        "track.set_arm":              [.mcu, .accessibility, .cgEvent],
        // #1693: header checkbox via AX press, read back by a fresh header lookup. No MCU or key route.
        "track.set_input_monitoring": [.accessibility],
        "track.duplicate":            [.midiKeyCommands, .cgEvent],
        "track.set_color":            [.accessibility],
        "track.set_automation":       [.mcu],  // §4.3.1 new command
        "track.create_stack":         [.midiKeyCommands, .cgEvent],
        "track.set_instrument":       [.accessibility],  // Library panel via AX + CGEvent
        "library.list":               [.accessibility],
        "library.scan_all":           [.accessibility],
        "library.resolve_path":       [.accessibility],

        // Mixer — #1906 phase 1: set_volume goes to the MCU fader first. MCU echo alone cannot
        // prove which strip moved, so the MCU handler requires the target track's own AX fader
        // reading before the write (else it sends nothing and AX takes over) and is State A only
        // when that reading shows the requested value afterwards. A request bound to a physical
        // mixer strip stays on AX. #1906 WP1: set_pan goes to the MCU V-Pot first as a closed
        // loop: the V-Pot is a relative rotation, so the handler reads the target's AX pan knob,
        // binds the strip by the Select probe (and the LCD name), turns by the remaining steps and
        // re-reads until the knob shows the requested -64...63 step. Anything unproven or not
        // landed is non-terminal and AX writes the absolute value.
        // #592: `mixer.set_input`, `mixer.set_output`, `mixer.toggle_eq`, `mixer.reset_strip`,
        // `plugin.list` and `automation.get_mode` used to sit in this table. None of them had an
        // implementation — the accessibility channel answered every one with a refusal string, and
        // for `toggle_eq` and `reset_strip` the `.mcu` they named first had no arm either, so the
        // table was promising a fallback that did not exist. A row states that an operation is real
        // and declares which surfaces may carry it; for these it declared a channel order for a
        // refusal. They come back when there is something behind them.
        "mixer.get_state":            [.mcu, .accessibility],
        "mixer.set_volume":           [.mcu, .accessibility],
        "mixer.set_pan":              [.mcu, .accessibility],
        // #291 R2: the output popup and the slot it is read back from are AX only.
        "mixer.set_output_verified":  [.accessibility],
        "mixer.get_output_verified":  [.accessibility],
        "mixer.get_input_bus_verified": [.accessibility],
        "mixer.set_input_bus_verified": [.accessibility],
        "mixer.get_send_destination_verified": [.accessibility],
        "mixer.set_send_output_verified": [.accessibility],
        "mixer.get_send_bypass_verified": [.accessibility],
        "mixer.set_send_bypass_verified": [.accessibility],
        "mixer.set_send_level_verified": [.osc, .accessibility],
        "mixer.set_send_mode_verified": [.accessibility],
        // #575: `mixer.set_output_volume`, `mixer.get_bus_routing` and `automation.get_parameter`
        // were removed from this table. Each had no caller AND no implementation — the channel they
        // named answers `Unsupported AX operation` / `Unknown MCU operation` for them, so a caller
        // who found one would have reached an exhausted chain. That is a stronger case than the two
        // system entries retired earlier, which at least had a channel that would have answered.
        "mixer.set_send":             [.mcu],
        "mixer.get_channel_strip":    [.mcu, .accessibility],
        "mixer.set_master_volume":    [.mcu],
        // #862: a bank move is an MCU verb and its only readback is the MCU LCD upper row, so
        // no other surface can carry it or prove it.
        "mixer.bank":                 [.mcu],
        "mixer.set_plugin_param":     [.scripter],  // public path narrowed to deterministic Scripter flow
        "plugin.insert":              [.accessibility],

        // Verified plugin surface (logic_plugins.*) — T3 / R16. AX-only, NO
        // fallback: a verified op that fell back to Scripter/MCU would fabricate
        // a false verified result and bury the real AX error (same rationale as
        // transport.set_tempo). Every verified-path State C is terminal
        // (HonestContract.terminalErrorCodes), so the router never continues
        // past them.
        //
        // #1906 Phase 2: the three writes below try the OSC surface first. It is a verifying
        // channel, not a send-only one: it sends nothing unless Logic's own reports prove the
        // track, insert and parameter, and it answers State A only from the value Logic echoes
        // after the write. Whatever it cannot prove is `surface_not_applicable` (non-terminal,
        // nothing sent) and the operation goes on to Accessibility, as it always did.
        "plugin.get_inventory":       [.osc, .accessibility],
        "plugin.get_host_parameter_manifest": [.accessibility],
        // #1906 Phase 2 (WP2): reads and the read-only change plan go to OSC first too; OSC
        // answers only from Logic's own reports, otherwise not-applicable and AX reads as before.
        "plugin.get_param_verified":  [.osc, .accessibility],
        "plugin.get_channel_eq_state_verified": [.osc, .accessibility],
        "plugin.plan_parameter_changes": [.osc],
        "plugin.set_param_verified":  [.osc, .accessibility],
        "plugin.set_eq_band_verified": [.osc, .accessibility],
        "plugin.insert_verified":     [.accessibility],
        "plugin.set_bypass_verified": [.osc, .accessibility],

        // MIDI — CoreMIDI only
        "midi.send_note":             [.coreMIDI],
        "midi.send_chord":            [.coreMIDI],
        "midi.play_sequence":         [.coreMIDI],
        "midi.send_cc":               [.coreMIDI],
        "midi.send_program_change":   [.coreMIDI],
        "midi.send_pitch_bend":       [.coreMIDI],
        "midi.send_aftertouch":       [.coreMIDI],
        "midi.send_sysex":            [.coreMIDI],
        "midi.list_ports":            [.coreMIDI],
        "midi.get_input_state":       [.coreMIDI],
        "midi.create_virtual_port":   [.coreMIDI],
        "midi.step_input":            [.coreMIDI],  // §4.3.1 new command

        // MIDI keycmd routing (T5 — PRD Issue#1 §4.3 AC-1.4). Each of the 7
        // send-style ops gets a sibling `*.keycmd` entry that pins the route
        // to MIDIKeyCommands. There is intentionally NO fallback chain: the
        // KeyCmd virtual port is the only surface that can deliver these
        // bytes once Logic's KeyCmd preset has been MIDI-Learned. A missing
        // KeyCmd channel surfaces as State C `port_unavailable` (T1) rather
        // than silently falling back to CoreMIDI, which would mask the
        // operator's setup gap. Membership of the keycmd suffix set is
        // mirrored in `bypassReadinessOps` below; the bidirectional
        // invariant is locked by `testRoutingTableInvariantBypassMatchesKeycmdSuffix`.
        "midi.send_cc.keycmd":             [.midiKeyCommands],
        "midi.send_note.keycmd":           [.midiKeyCommands],
        "midi.send_chord.keycmd":          [.midiKeyCommands],
        "midi.send_program_change.keycmd": [.midiKeyCommands],
        "midi.send_pitch_bend.keycmd":     [.midiKeyCommands],
        "midi.send_aftertouch.keycmd":     [.midiKeyCommands],
        "midi.play_sequence.keycmd":       [.midiKeyCommands],

        // MIDI file import — AX menu path only (AppleScript path abandoned:
        // NSWorkspace.open on .mid creates new project instead of importing)
        "midi.import_file":           [.accessibility],

        // MMC
        "mmc.play":                   [.coreMIDI],
        "mmc.stop":                   [.coreMIDI],
        "mmc.record_strobe":          [.coreMIDI],
        "mmc.record_exit":            [.coreMIDI],
        "mmc.locate":                 [.coreMIDI],
        "mmc.pause":                  [.coreMIDI],

        // Navigation — goto_bar is handled by NavigateDispatcher via
        // transport.goto_position (AX bar-slider); no nav.goto_bar route needed.
        //
        // v3.4.0 (H-2 enterprise review): `NavigateDispatcher.goto_marker`
        // no longer routes to `nav.goto_marker` for any caller path —
        // warm-cache hits go via `transport.goto_position` and cold-cache
        // hits return State C `element_not_found`. The legacy CC 38 keycmd
        // (which advances to "next marker" regardless of index) was
        // confusing target-faithful semantics. The routing table entry is
        // preserved so direct callers (live-e2e harness, future
        // dispatchers, or operators sending the operation key manually
        // via the router) still resolve to the keycmd path; from the
        // primary `logic_navigate` tool surface this entry is now dead
        // weight by design.
        "nav.goto_marker":            [.midiKeyCommands, .cgEvent],
        "nav.open_marker_list":       [.accessibility],
        "nav.release_marker_list":    [.accessibility],
        "nav.create_marker":          [.accessibility],
        // A channel that cannot express the operation's target must not be in that operation's chain.
        // `delete_marker` takes an `index`; the MIDI key-command rung has no way to carry it and can
        // only fire CC 45 at whichever marker happens to be selected. It also requires a manual MIDI
        // Learn, so on a default install it did nothing while reporting a readback problem.
        "nav.delete_marker":          [.accessibility],
        "nav.rename_marker":          [.accessibility],
        "nav.get_markers":            [.accessibility],
        "nav.capture_markers":        [.accessibility],
        "nav.zoom_to_fit":            [.midiKeyCommands, .cgEvent],
        // #109: AX-first — the arrange Horizontal-Zoom AXSlider honours AXValue
        // writes (unlike faders/playhead), so set_zoom now lands a verified
        // zoom level instead of an unmappable, unverifiable key command. Keeps
        // the key-command + CGEvent fallbacks for when the slider isn't found.
        "nav.set_zoom_level":         [.accessibility, .midiKeyCommands, .cgEvent],
        "nav.set_vertical_zoom_level": [.accessibility],

        // Editing — MIDIKeyCommands primary, CGEvent fallback
        // #864 — AX FIRST. The MIDI key-command rung sends CC 30/31 on channel 16, which does
        // nothing unless the operator bound it in Controller Assignments, and because a send-only
        // channel succeeds at the wire the `.cgEvent` rung behind it was never reached. Measured:
        // two inserted plug-ins survived two `edit.undo` calls that each answered success. The AX
        // path presses Logic's own Edit-menu entry and reads the entry back, so it is the only rung
        // that can report what it did.
        "edit.undo":                  [.accessibility, .midiKeyCommands, .cgEvent],
        "edit.redo":                  [.accessibility, .midiKeyCommands, .cgEvent],
        "edit.cut":                   [.midiKeyCommands, .cgEvent],
        "edit.copy":                  [.midiKeyCommands, .cgEvent],
        "edit.paste":                 [.midiKeyCommands, .cgEvent],
        "edit.delete":                [.midiKeyCommands, .cgEvent],
        "edit.select_all":            [.midiKeyCommands, .cgEvent],
        "edit.split":                 [.midiKeyCommands, .cgEvent],
        "edit.join":                  [.midiKeyCommands, .cgEvent],
        "edit.quantize":              [.accessibility],
        "edit.bounce_in_place":       [.midiKeyCommands, .cgEvent],
        "edit.normalize":             [.midiKeyCommands, .cgEvent],
        "edit.toggle_step_input":     [.accessibility, .midiKeyCommands, .cgEvent],
        // #1692: Edit > Repeat > Once through Accessibility, scope named and region count read back.
        // No key-command rung: it would repeat whatever is selected, whatever scope was asked for.
        "edit.duplicate":             [.accessibility],

        // Exact AX owns the full qualified lifecycle: either an already
        // visible chooser or zero AX windows -> exact File > New -> exact
        // Empty Project -> exact Choose. No AppleScript/CGEvent fallback may
        // create an ambiguous document after this route rejects.
        "project.new":                [.accessibility],
        "project.open":               [.appleScript],
        // #110: AppleScript-first — the direct `save front document` is the
        // reliable writer and lets the channel verify the .logicx package was
        // (re)written on disk (export/bounce prerequisite). KeyCmd/CGEvent
        // remain as fallbacks (e.g. AppleScript automation denied).
        "project.save":               [.appleScript, .midiKeyCommands, .cgEvent],
        // An AppleScript fallback can create the target bundle and then time
        // out behind Creator Studio's Save AXDialog, turning one operation into
        // a partial write. The exact AX route owns the whole interaction.
        "project.save_as":            [.accessibility],
        "project.close":              [.appleScript, .cgEvent],
        "project.get_info":           [.accessibility],
        "project.get_tempo_map":      [.accessibility],
        "project.bounce":             [.accessibility, .midiKeyCommands, .cgEvent],
        // #1695: the PCM-contract helper. Accessibility only: a key-command fallback would open the
        // dialog without the contract's settings.
        "project.bounce_pcm":         [.accessibility],
        "project.is_running":         [],
        "project.launch":             [.appleScript],
        "project.quit":               [.appleScript],

        // Views — MIDIKeyCommands primary
        // An explicit final state is AX-only: a blind key fallback cannot express it.
        "view.set_mixer_visibility":  [.accessibility],
        "view.toggle_mixer":          [.midiKeyCommands, .cgEvent],
        "view.toggle_piano_roll":     [.midiKeyCommands, .cgEvent],
        "view.toggle_score_editor":   [.midiKeyCommands, .cgEvent],
        "view.toggle_step_editor":    [.midiKeyCommands, .cgEvent],
        "view.toggle_library":        [.midiKeyCommands, .cgEvent],
        "view.toggle_inspector":      [.midiKeyCommands, .cgEvent],
        "view.toggle_smart_controls": [.midiKeyCommands, .cgEvent],
        "view.toggle_automation":     [.midiKeyCommands, .cgEvent],
        "view.toggle_plugin_windows": [.midiKeyCommands, .cgEvent],

        // Regions
        //
        // #575: `region.select`, `.loop`, `.set_name`, `.move` and `.resize` used to sit here. They
        // were never implemented — the channel answered all five with "Region operations not yet
        // implemented via AX" — so the rows claimed a channel order for a refusal. A routing entry
        // is a statement that an operation is real and says which surfaces may carry it; for these
        // it advertised a contract to a caller who could only ever be told no. The rows come back
        // when there is something behind them.
        "region.get_regions":         [.accessibility],
        // Reserved for a future region-editor tool that picks up the freshly
        // imported region and aligns it to the playhead. Currently unused by
        // any dispatcher (record_sequence handles positioning via SMFWriter
        // + transport.goto_position bar=1 before import).
        "region.select_last":         [.accessibility],
        "region.move_to_playhead":    [.accessibility],
        "region.rename":              [.accessibility],
        "chord.write":                [.accessibility],
        "chord.read":                 [.accessibility],

        // Plugins — bypass/remove intentionally omitted from the routing
        // table: no channel has a deterministic implementation. insert is
        // reintroduced only through an allowlisted AX mixer-slot path.
        "plugin.remove":              [.accessibility],  // #1618 slot menu "No Plug-in", chain readback
        "plugin.set_param":           [.scripter],  // deterministic plugin parameter path
        "plugin.scan_presets":        [.accessibility],  // F2 — AX-only ladder (AXShowMenu→AXPress); ADR-001 removed the CGEvent popup last-resort

        // Automation
        "automation.set_mode":        [.mcu, .midiKeyCommands, .cgEvent],
        "automation.toggle_view":     [.midiKeyCommands, .cgEvent],

        // Note manipulation
        "note.up_semitone":           [.midiKeyCommands, .cgEvent],
        "note.down_semitone":         [.midiKeyCommands, .cgEvent],
        "note.up_octave":             [.midiKeyCommands, .cgEvent],
        "note.down_octave":           [.midiKeyCommands, .cgEvent],

        // System — no channel needed. An empty chain is not a defect here: these are answered by
        // the dispatcher itself, and the entry exists so the router knows the operation is real.
        //
        // `system.cache_state` and `system.refresh` used to sit here too and were removed (#575).
        // Nothing in Sources/ routed either, and `system.refresh` was shadowed by the registered
        // `system.refresh_cache` that every caller and every hint string actually names. A routed
        // operation nobody calls is also absent from `OperationRegistry`, so the exhaustiveness
        // gates cannot see it — the entry was carrying no contract and no caller.
        "system.health":              [],
        "system.permissions":         [],
    ]
}
