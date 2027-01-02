/// The command lines of `logic_system help` (#2073). What stands between the braces comes from the
/// registry, like `docs/COMMAND-PARAMETERS.md`; only the sentence behind the dash is written here.
extension CommandSchemaProjection {
    static func helpSection(tool: String) -> String {
        let entries = documentationEntries().filter { $0.tool == tool }.sorted { $0.command < $1.command }
        let confirms = entries.contains { $0.allowedParams.contains("confirmed") }
        let lines = entries.map { entry in
            "  \(entry.command) -> \(helpParameters(entry))" + (helpSentences[entry.id].map { " — \($0)" } ?? "")
        }
        return (["\(tool) commands:", "(a | b) = one of them, ? = optional."
            + (confirms ? " A command that shows confirmed: true is refused without it." : "")]
            + lines + (helpNotes[tool].map { ["", $0] } ?? [])).joined(separator: "\n")
    }

    /// Required groups first, then the optional parameters.
    static func helpParameters(_ entry: OperationCatalogEntry) -> String {
        let contract = contract(for: entry)
        func type(_ key: String) -> String {
            if key == "confirmed" { return "true" }
            guard let rule = contract?.params[key], let kind = rule.kind else { return "" }
            return rule.allowed?.joined(separator: "|") ?? helpTypes[kind] ?? kind.rawValue
        }
        func field(_ keys: [String], optional: Bool = false) -> String {
            let type = type(keys[0])
            return keys.joined(separator: "|") + (optional ? "?" : "") + (type.isEmpty ? "" : ": \(type)")
        }
        var groups = contract?.required ?? []
        if ["l2", "l3"].contains(entry.confirmation), !groups.contains(["confirmed"]) { groups.append(["confirmed"]) }
        var shown = Set<String>()
        var parts = groups.map { group -> String in
            var alternatives: [(type: String?, keys: [String])] = []
            for alternative in group {
                let keys = OperationParameterContract.keys(of: alternative)
                shown.formUnion(keys)
                let kind = keys.count == 1 ? type(keys[0]) : nil
                if let kind, let last = alternatives.last, last.type == kind {
                    alternatives[alternatives.count - 1].keys += keys
                } else {
                    alternatives.append((kind, keys))
                }
            }
            let written = alternatives.map { $0.type == nil ? $0.keys.map { field([$0]) }.joined(separator: " and ") : field($0.keys) }
            return group.count == 1 ? written[0] : "(" + written.joined(separator: " | ") + ")"
        }
        parts += entry.allowedParams.filter { !shown.contains($0) }.map { key in
            let needs = contract?.dependentRequired[key]?.sorted() ?? []
            return field([key], optional: true) + (needs.isEmpty ? "" : " (needs \(needs.joined(separator: " and ")))")
        }
        return parts.isEmpty ? "{}" : "{ " + parts.joined(separator: ", ") + " }"
    }

    private static let helpTypes: [ParamKind: String] = [
        .integer: "Int", .number: "Float", .scalar: "String", .string: "String", .boolean: "Bool", .booleanLike: "Bool",
        .object: "Object", .listOrString: "[..]|String", .array: "[..]", .stringOrInteger: "String|Int",
    ]

    /// By operation id. A command whose name says it all has none.
    private static let helpSentences: [String: String] = [
        "transport.rewind": "one bar back, then stops",
        "transport.fast_forward": "one bar on, then stops",
        "transport.rewind_continuous": "winds until stop",
        "transport.fast_forward_continuous": "winds until stop",
        "transport.set_tempo": "BPM, 5 to 990",
        "transport.goto_position": "bar 1..43201; position is bar.beat.sub.tick or, over the control surface only, HH:MM:SS:FF",
        "transport.set_cycle_range": "unsupported on Logic 13: State C not_implemented, nothing written",

        "tracks.select": "name: the exact one, else one that contains it",
        "tracks.arm": "leaves an already armed track as it is",
        "tracks.arm_only": "disarms all others",
        "tracks.delete": "expected_name is the track's present name",
        "tracks.duplicate": "expected_name is the track's present name",
        "tracks.list_library": "mode ax (default): the first 200 rows Logic shows; disk: the factory Library",
        "tracks.record_sequence": "notes \"pitch,offsetMs,durMs[,vel[,ch]];...\"; imported as a MIDI file onto a new track, or onto target_track where it has no region; loads no instrument",
        "tracks.resolve_path": "looks a Library path up in the cache",
        "tracks.scan_library": "Logic's instrument patches on disk",
        "tracks.scan_plugin_presets": "the Setting menu of the focused plug-in window, or with mode disk and plugin its .pst files",
        "tracks.set_automation": "State A needs the mode read back",
        "tracks.set_color_verified": "colors 1-96; saves the project",
        "tracks.set_instrument": "path from resolve_path",
        "tracks.sort_verified": "expected_order: every track's target_ref in the order wanted",
        "tracks.stack": "every action but read changes the tracks; move, add and remove need confirmed, add and remove also save",

        "mixer.bank": "moves the control surface by eight strips per step, count 1-31",
        "mixer.ensure_aux_bus_verified": "the first call is a preview; repeat it with the key and hash it returns",
        "mixer.remove_aux_bus_verified": "takes back what ensure_aux_bus_verified made",
        "mixer.insert_plugin": "into the first empty slot unless slot is given; never replaces one",
        "mixer.remove_plugin": "plugin_name must be the one in that slot",
        "mixer.set_volume": "dB as Logic writes it: \"-6.0\", \"-∞\"",
        "mixer.set_master_volume": "dB; the Mixer must show the Master strip",
        "mixer.set_pan": "-1.0 to 1.0",
        "mixer.set_send_level_verified": "both in dB as Logic writes them",
        "mixer.set_send_mode_verified": "post_pan, post_fader or pre_fader",
        "mixer.set_send_output_verified": "destination no_send removes the Send",
        "mixer.set_side_chain_verified": "source kind none, bus, input or track",

        "midi.export_track_midi": "to a new absolute .mid path",
        "midi.import_file": "absolute .mid path, at most 10 MB; wait for verified before the next one",
        "midi.list_ports": "same as logic://midi/ports",
        "midi.mmc_locate": "time is HH:MM:SS:FF",
        "midi.play_sequence": "\"pitch,offsetMs,durMs[,vel[,ch]];...\", at most 256 notes",
        "midi.read_region_events": "compares with the record_sequence that sequence_ref names",
        "midi.read_selected_region_events": "select one MIDI region and open its Event tab first",
        "midi.read_track_notes": "through Logic's own MIDI export",
        "midi.send_chord": "1 to 128 notes",
        "midi.send_pitch_bend": "value 0-16383, centre 8192; signed_value -8192 to 8191",
        "midi.send_sysex": "at most 1024 bytes",
        "midi.transform_region": "action preview (region_ref and one change), then apply, status or compensate (plan_ref); apply and compensate need save_project: true",

        "edit.bounce_in_place": "the selected regions",
        "edit.create_region": "one empty bar on a software instrument track; track_name is its present name",
        "edit.duplicate": "the selection by default",
        "edit.join": "needs two selected regions",
        "edit.move_to_playhead": "the selected region",
        "edit.paste": "at the playhead",
        "edit.quantize": "the selected regions",
        "edit.region_tempo": "of the one selected audio region; without parameters it only reads",
        "edit.rename_region": "the one region that starts there; a new name needs replace_existing: true",
        "edit.split": "the selected regions at the playhead",
        "edit.write_chord": "on the Chord Track; replace_existing changes a chord that is there",

        "navigate.capture_markers": "reads all markers; may open the Marker List for a moment",
        "navigate.create_marker": "at the bar nearest to the playhead",
        "navigate.set_zoom": "in, out, fit or 1-10; vertical has no fit",
        "navigate.toggle_view": "mixer, piano_roll, score, step_editor, library, inspector or automation; visible only for mixer and library",
        "navigate.zoom_to_fit": "the selected regions, or all",

        "project.apply_session_repair": "carries out an approved plan",
        "project.bounce": "writes a file and reads its header back; wav, aiff or caf, 16, 24 or 32f bit; range project or cycle; overwrite refuse (default), replace or unique",
        "project.cleanup_apply": "one rename step of cleanup_plan",
        "project.cleanup_plan": "read-only",
        "project.close": "with unsaved changes saving \"yes\" or \"no\" is needed",
        "project.quit": "with unsaved changes saving \"yes\" or \"no\" is needed; it holds for every open project",
        "project.export_plan": "dry run",
        "project.export_run": "bounces or exports what export_plan listed",
        "project.export_resume": "goes on with an interrupted run; not for stems",
        "project.get_regions": "the visible ones; complete is false",
        "project.inspect_session": "tracks, strips, routing; its references are what other commands take",
        "project.offline_edit": "edits a copy of a closed project; owned: true replaces one that an earlier call made",
        "project.offline_read": "a closed project; with midi_region it writes that region to midi_destination",
        "project.open": "absolute .logicx path",
        "project.organize_plan": "names, colors, order and folders; writes nothing",
        "project.plan_session_repair": "writes nothing",
        "project.save": "the named project, else the one last used here",
        "project.save_as": "absolute .logicx path",
        "project.set_tempo_event": "generation, path and events from logic://tempo/map; the Tempo List must be open",
        "project.tempo_mode": "without parameters it only reads",

        "audio.analyze_file": "read-only; absolute path; loudness, peak, silence, format; the limits are numbers",
        "audio.analyze_spectrum": "energy per band",
        "audio.compare_spectra": "after minus before",
        "audio.recommend_compressor": "advice only",
        "audio.recommend_eq": "advice only",

        "plugins.apply_parameters_verified": "a list, put back when one row fails; needs setup_control_surface with surface osc",
        "plugins.get_channel_eq_state_verified": "all eight bands",
        "plugins.get_host_parameter_manifest": "every row of the Controls view; read-only",
        "plugins.get_inventory": "the plug-ins on one strip",
        "plugins.get_param_verified": "reads one parameter",
        "plugins.get_parameters_verified": "reads all; needs setup_control_surface with surface osc",
        "plugins.insert_verified": "Gain, Channel EQ or Compressor; mode \"duplicate_applyback\"",
        "plugins.plan_parameter_changes": "writes nothing",
        "plugins.set_eq_band_verified": "unit raw_ax_value, Hz, dB or Q; mode \"duplicate_applyback\"",
        "plugins.set_param_verified": "mode \"duplicate_applyback\"",
        "plugins.undo_parameters_verified": "puts an applied list back",

        "system.clear_traces": "deletes diagnostic evidence",
        "system.dialog_respond": "every button but Cancel needs confirm: true",
        "system.dialog_state": "the dialog Logic has open",
        "system.doctor": "read-only diagnosis in this client",
        "system.export_support_bundle": "local files, never uploaded",
        "system.health": "channels, permissions, cache",
        "system.help": "one category, or all",
        "system.permissions": "request: true asks macOS for Automation access if it was never asked",
        "system.refresh_cache": "reads Logic again",
        "system.saga_cancel": "State B until the way back is journaled",
        "system.saga_execute": "runs the steps in order and takes them back when one fails",
        "system.saga_preflight": "checks the steps; writes nothing",
        "system.saga_status": "from this session's journal",
        "system.setup_arm_key": "consent \"true\"; only if Logic has no key for arming",
        "system.setup_control_surface": "consent \"true\"; surface osc or osc_off, default Mackie Control",
        "system.setup_midi_key_commands": "consent is the string \"true\"; check only looks",
    ]

    private static let helpNotes: [String: String] = [
        "logic_transport": "Read state via resource: logic://transport/state",
        "logic_tracks": "Read state via resources: logic://tracks, logic://tracks/{index}",
        "logic_mixer": """
            track is the index in logic://tracks; an Aux or Stereo Out is named by its mix_ target_ref.
            destination, source, expected_current: { kind: bus, number }, { kind: physical, ports: [a, b] } or { kind: stereo_output }.
            Read state via resource: logic://mixer
            """,
        "logic_midi": "Read ports via resource: logic://midi/ports",
        "logic_project": "Read project info via resource: logic://project/info",
        "logic_plugins": """
            Compressor mix, limiter_threshold, input_gain, and output_gain are read-only: raw_ax_value plus verbatim observed_display; none grants a write method. set_param_verified writes Compressor ratio (unit ':1', 1 to 30), attack ('ms', 0 to 200), release ('ms', 5 to 5000), makeup ('dB', -20 to 50) and knee ('none', 0 to 1) as a number Logic shows, or with raw_ax_value.
            Compressor circuit_type, auto_gain, and distortion are read-only current strings; they do not open the popups or claim complete choice lists.
            Verified writes return State A only after the value read back matches.
            """,
        "logic_system": """
            step = { operation_id: String, target_ref?: String, params: Object,
                     expected_inverse: { operation_id: String, value_parameter: String } }
            Two plug-in pairs can be steps, both on one occupied ins_ reference, with the plan_hash of saga_preflight as confirmed_plan_hash:
              Compressor threshold (raw 0..100 percent) + limiter_on (Bool), params { param, unit, value, expected_before };
              Channel EQ band "Peak 1", parameter "frequency" (Hz) + "gain" (dB), params { band, parameter, unit, value, expected_before, recommendation },
              expected_before in raw_ax_value, the same recommendation { artifact_fingerprint, center_hz, gain_db, q } on both; Q is not applied.
            Saga execution is ordered best-effort work with compensation. It does not promise all-or-nothing completion or durable recovery.
            The journal is cleared when the server session ends.

            Categories: transport, tracks, mixer, midi, edit, navigate, project, audio, plugins, system
            Read health via resource: logic://system/health
            Legacy manual-channel records do not qualify unattended execution.
            """,
    ]
}
