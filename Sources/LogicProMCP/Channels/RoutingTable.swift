import Foundation

// WS2 (enterprise refactor): the V2 routing-table literal, relocated verbatim
// out of ChannelRouter.swift. Same name / type / (internal) visibility — a pure
// move so the wire-facing route map is unchanged (golden-snapshot pinned;
// RoutingAuditInvariantTests + ChannelRouterTests read ChannelRouter.v2RoutingTable).
extension ChannelRouter {
    /// V2 routing table: MCU primary for mixer/transport/track state, MIDIKeyCommands for editing.
    /// PRD §4.3 + §4.3.1 contract changes.
    static let v2RoutingTable: [String: [ChannelID]] = [
        // A row has a second channel only where the first one can answer `notSent`: its control is
        // not there, or its target could not be proved. An answer after something was sent ends the
        // request (`ChannelResult`).
        //
        // Transport: the control bar's own controls. They take a press with another app in front
        // (measured on Logic 13.0, 2026-12-22). MCU carries a control bar without the control.
        "transport.play":             [.accessibility, .mcu],
        "transport.stop":             [.accessibility, .mcu],
        "transport.record":           [.accessibility, .mcu],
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
        "transport.toggle_cycle":     [.mcu, .accessibility],
        // #1516: MCU Click toggled `Metronome Click` with TextEdit frontmost (ko, Logic 13, 2026-12-12);
        // CGEvent postToPid did not. No CGEvent route: a key cannot tell which
        // way a toggle goes. The learned MIDI key command is last.
        "transport.toggle_metronome": [.mcu, .accessibility, .midiKeyCommands],
        // AX only — MIDIKeyCommands / CGEvent can't convey the tempo value
        // (MCU set_tempo CC fires blindly, no shortcut actually sets value).
        // Router fallback just obscures the real AX error message.
        "transport.set_tempo":        [.accessibility],
        "transport.get_state":        [.accessibility],
        // Internal read (#1029 review, R-02): the tempo slider on its own, an error when it was not
        // read. transport.get_state cannot say so, because its tempo keeps the model's 120 default.
        // Pause and play size their stillness gap from this.
        "transport.get_tempo":        [.accessibility],
        // Logic's own Go To Position dialog first. The MCU route searches with MMC locates, which
        // Apple does not list among the MMC commands Logic obeys: where Logic ignores them, or no
        // locate time lands exactly, it has already sent something and must end the request. It
        // carries what the dialog route does not (SMPTE positions). navigate.goto_bar and
        // goto_marker reach Logic through this row.
        "transport.goto_position":    [.accessibility, .mcu, .cgEvent],
        "transport.set_cycle_range":  [.accessibility],
        "transport.toggle_count_in":  [.accessibility],
        "transport.toggle_autopunch": [.accessibility],
        "transport.capture_recording":[.midiKeyCommands],

        // Track state reading
        "track.get_tracks":           [.accessibility],
        "track.get_selected":         [.accessibility],

        // Track mutation — MCU for mute/solo/arm/select, the Track menu for creation
        // #1906 phase 1: MCU Select first; the MCU handler reads the selected track before and
        // after the press and refuses, sending nothing, when it cannot, so AX takes over.
        "track.select":               [.mcu, .accessibility],
        "track.create_audio":         [.accessibility, .cgEvent],
        "track.create_instrument":    [.accessibility, .cgEvent],
        "track.create_drummer":       [.accessibility],
        "track.create_external_midi": [.accessibility],
        // One route: a second one would act on whatever the first left selected.
        "track.delete":               [.accessibility],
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
        // unproven strip binding) sends nothing (`notSent`) and the router walks
        // on to AX (#1020, #862).
        "track.set_mute":             [.mcu, .accessibility],
        "track.set_solo":             [.mcu, .accessibility],
        "track.set_arm":              [.mcu, .accessibility],
        // #1693: header checkbox via AX press, read back by a fresh header lookup. No MCU or key route.
        "track.set_input_monitoring": [.accessibility],
        "track.duplicate":            [.accessibility],
        "track.set_color":            [.accessibility],
        "track.set_automation":       [.mcu],  // §4.3.1 new command
        "track.create_stack":         [.midiKeyCommands],
        "track.set_instrument":       [.accessibility],  // Browser row through its element, no click
        "library.list":               [.accessibility],
        "library.scan_all":           [.accessibility],
        "library.resolve_path":       [.accessibility],

        // Mixer: a fader and a pan knob are moved on their own element, where Logic writes the value.
        // #592: `mixer.set_input`, `mixer.set_output`, `mixer.toggle_eq`, `mixer.reset_strip`,
        // `plugin.list` and `automation.get_mode` used to sit in this table. None of them had an
        // implementation — the accessibility channel answered every one with a refusal string, and
        // for `toggle_eq` and `reset_strip` the `.mcu` they named first had no arm either, so the
        // table was promising a fallback that did not exist. A row states that an operation is real
        // and declares which surfaces may carry it; for these it declared a channel order for a
        // refusal. They come back when there is something behind them.
        "mixer.get_state":            [.accessibility],
        "mixer.set_volume":           [.accessibility],
        "mixer.set_pan":              [.accessibility],
        // #291 R2: the output popup and the slot it is read back from are AX only.
        "mixer.set_output_verified":  [.accessibility],
        "mixer.get_output_verified":  [.accessibility],
        "mixer.get_input_bus_verified": [.accessibility],
        "mixer.set_input_bus_verified": [.accessibility],
        "mixer.get_send_destination_verified": [.accessibility],
        "mixer.set_send_output_verified": [.accessibility],
        "mixer.get_send_bypass_verified": [.accessibility],
        "mixer.set_send_bypass_verified": [.accessibility],
        "mixer.set_send_level_verified": [.accessibility],
        "mixer.set_send_mode_verified": [.accessibility],
        "mixer.ensure_aux_bus_verified": [.accessibility],
        "mixer.remove_aux_bus_verified": [.accessibility],
        "mixer.get_side_chain_verified": [.accessibility],
        "mixer.set_side_chain_verified": [.accessibility],
        // #575: `mixer.set_output_volume`, `mixer.get_bus_routing` and `automation.get_parameter`
        // were removed from this table. Each had no caller AND no implementation — the channel they
        // named answers `Unsupported AX operation` / `Unknown MCU operation` for them, so a caller
        // who found one would have reached an exhausted chain. That is a stronger case than the two
        // system entries retired earlier, which at least had a channel that would have answered.
        "mixer.set_send":             [.mcu],
        "mixer.get_channel_strip":    [.accessibility],
        "mixer.set_master_volume":    [.accessibility],
        // #862: a bank move is an MCU verb and its only readback is the MCU LCD upper row, so
        // no other surface can carry it or prove it.
        "mixer.bank":                 [.mcu],
        "mixer.set_plugin_param":     [.scripter],  // public path narrowed to deterministic Scripter flow
        "plugin.insert":              [.accessibility],

        // Verified plugin surface (logic_plugins.*) — T3 / R16. AX-only, NO
        // fallback: a verified op that fell back to Scripter/MCU would fabricate
        // a false verified result and bury the real AX error (same rationale as
        // transport.set_tempo).
        //
        // #1906 Phase 2: the three writes below try the OSC surface first. It is a verifying
        // channel, not a send-only one: it sends nothing unless Logic's own reports prove the
        // track, insert and parameter, and it answers State A only from the value Logic echoes
        // after the write. Whatever it cannot prove is `surface_not_applicable` (nothing
        // sent) and the operation goes on to Accessibility, as it always did.
        "plugin.get_inventory":       [.osc, .accessibility],
        "plugin.get_host_parameter_manifest": [.accessibility],
        // #1906 Phase 2 (WP2): reads and the read-only change plan go to OSC first too; OSC
        // answers only from Logic's own reports, otherwise not-applicable and AX reads as before.
        "plugin.get_param_verified":  [.osc, .accessibility],
        "plugin.get_channel_eq_state_verified": [.osc, .accessibility],
        "plugin.plan_parameter_changes": [.osc],
        "plugin.get_parameters_verified": [.osc],
        "plugin.apply_parameters_verified": [.osc],
        "plugin.undo_parameters_verified": [.osc],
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
        "nav.goto_marker":            [.midiKeyCommands],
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
        "nav.zoom_to_fit":            [.cgEvent],
        // Accessibility alone: the slider of the Tracks area. No key says a level or an area.
        "nav.set_zoom_level":         [.accessibility],

        // Editing — Logic's Edit menu items, pressed once and judged by the regions read afterwards. One
        // route: a second one would act on whatever the first one left selected.
        "edit.undo":                  [.accessibility],
        "edit.redo":                  [.accessibility],
        "edit.cut":                   [.accessibility],
        "edit.copy":                  [.accessibility],
        "edit.paste":                 [.accessibility],
        "edit.delete":                [.accessibility],
        "edit.select_all":            [.accessibility],
        "edit.split":                 [.accessibility],
        "edit.join":                  [.accessibility],
        // record_sequence's target form only; no tool command reaches it.
        "edit.move_to_focused_track": [.accessibility],
        "edit.quantize":              [.accessibility],
        "edit.bounce_in_place":       [.cgEvent],
        "edit.normalize":             [.midiKeyCommands],
        "edit.toggle_step_input":     [.accessibility],
        // #1692: Edit > Repeat > Once through Accessibility, scope named and region count read back.
        // No key-command rung: it would repeat whatever is selected, whatever scope was asked for.
        "edit.duplicate":             [.accessibility],

        // Exact AX owns the full qualified lifecycle: either an already
        // visible chooser or zero AX windows -> exact File > New -> exact
        // Empty Project -> exact Choose. No AppleScript/CGEvent fallback may
        // create an ambiguous document after this route rejects.
        "project.new":                [.accessibility],
        "project.open":               [.appleScript],
        // One route: a command addressed to the document with the named path, sent once. A key, a menu
        // item or an AppleScript "front document" acts on whatever is in front by then.
        "project.save":               [.accessibility],
        // An AppleScript fallback can create the target bundle and then time
        // out behind Creator Studio's Save AXDialog, turning one operation into
        // a partial write. The exact AX route owns the whole interaction.
        "project.save_as":            [.accessibility],
        "project.close":              [.accessibility],
        "project.get_info":           [.accessibility],
        "project.get_tempo_map":      [.accessibility],
        // Accessibility only: a key would open the panel without the caller's settings, folder and name.
        "project.bounce":             [.accessibility],
        "project.is_running":         [],
        "project.launch":             [.appleScript],
        "project.quit":               [.accessibility],

        // Views
        // An explicit final state is AX-only: a blind key fallback cannot express it.
        "view.set_mixer_visibility":  [.accessibility],
        "view.toggle_mixer":          [.cgEvent],
        "view.toggle_piano_roll":     [.cgEvent],
        "view.toggle_score_editor":   [.cgEvent],
        "view.toggle_step_editor":    [.midiKeyCommands],
        "view.toggle_library":        [.cgEvent],
        "view.toggle_inspector":      [.midiKeyCommands],
        "view.toggle_smart_controls": [.midiKeyCommands],
        "view.toggle_automation":     [.midiKeyCommands],
        "view.toggle_plugin_windows": [.midiKeyCommands],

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
        "region.create":              [.accessibility],
        "chord.write":                [.accessibility],
        "chord.read":                 [.accessibility],

        // Plugins — bypass/remove intentionally omitted from the routing
        // table: no channel has a deterministic implementation. insert is
        // reintroduced only through an allowlisted AX mixer-slot path.
        "plugin.remove":              [.accessibility],  // #1618 slot menu "No Plug-in", chain readback
        "plugin.set_param":           [.scripter],  // deterministic plugin parameter path
        "plugin.scan_presets":        [.accessibility],  // F2 — AX-only ladder (AXShowMenu→AXPress); ADR-001 removed the CGEvent popup last-resort

        // Automation
        "automation.set_mode":        [.midiKeyCommands],
        "automation.toggle_view":     [.cgEvent],

        // Note manipulation
        "note.up_semitone":           [.midiKeyCommands],
        "note.down_semitone":         [.midiKeyCommands],
        "note.up_octave":             [.midiKeyCommands],
        "note.down_octave":           [.midiKeyCommands],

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
