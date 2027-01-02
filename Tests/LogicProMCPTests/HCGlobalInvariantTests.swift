import Foundation
import MCP
import Testing
@testable import LogicProMCP

// Nested in `OperationTraceTests`, which is `.serialized`, so this suite never runs beside another
// test that sets LOGIC_MCP_SUPPORT_BUNDLE_ROOT_OVERRIDE, a process-wide variable: one test's restore
// unset it in the middle of another (#1045 review round 2). `.serialized` orders only the tests
// inside one suite, so every test that sets it lives under that suite.
extension OperationTraceTests {
@Suite("HC global invariant")
struct HCGlobalInvariantTests {
    private enum Invariant {
        case minimumV1
        case midiStateB
    }

    private struct RouteCase {
        let tool: String
        let command: String
        let params: [String: Value]
        let operation: String
        let destinations: [ChannelID]
        let invariant: Invariant

        var id: String { "\(tool).\(command)" }
        var label: String { "\(id) -> \(operation)" }
    }

    private struct Fixtures {
        let existingProjectPath: String
        let saveAsProjectPath: String
        let supportBundlePath = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-support-bundle-\(UUID().uuidString)").path
    }

    private static let hcInvariantAllowlist: Set<String> = [
        "logic_tracks.record_sequence",
        "logic_midi.import_file",
        "logic_project.export_run",
        "logic_project.export_resume",
        "logic_project.launch",
        "logic_project.quit",
        // Consent-gated live Key Commands GUI drive (#413): not headlessly
        // HC-checkable — it needs the real Logic Key Commands window.
        "logic_system.setup_arm_key",
        // Consent-gated live Control Surface Setup drive (#884): same class. It needs the real
        // Setup window, the real Install picker, and this server's own virtual MIDI endpoints to
        // exist so the port popups offer them.
        //
        // RULED OUT: giving it a RouteCase with no `consent`, which WOULD pass. `.minimumV1` asks
        // only for `success`, `verified` and `state`, and the consent refusal is a well-formed
        // State C envelope — so the route would be counted as HC-checked while nothing ever
        // reached the drive it exists to perform. That is a check that cannot fail, and this file
        // would then report full coverage of a route it had never entered.
        "logic_system.setup_control_surface",
        // #1696: answers whatever dialog is on screen; a RouteCase would need a live modal. Its
        // refusal and press paths are covered against a fake AX tree in Issue1696ClientDialogTests.
        "logic_system.dialog_respond",
        // Consent-gated live Key Commands inspection (#1516): the public route opens Logic's real
        // Key Commands window. A no-consent RouteCase would only prove the refusal envelope and
        // falsely credit the live inspection as HC-checked. Focused tests inject the inspection
        // outcome and cover both the conservative readback and cleanup-preserving failure paths.
        "logic_system.setup_midi_key_commands",
    ]

    // Ratchet: this may only shrink as live-only / legacy non-HC routes become headlessly
    // HC-checkable. Raised 8 -> 9 on 2026-11-08 for `logic_system.setup_midi_key_commands` — a NEW
    // live-only route rather than an old one lingering, and the reason it cannot be checked
    // headlessly is written beside it above.
    private static let hcInvariantAllowlistMaxCount = 10

    private static func makeLogicProjectPath(name: String = UUID().uuidString, create: Bool) throws -> String {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent(name)
            .appendingPathExtension("logicx")
        if create {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            let resources = path.appendingPathComponent("Resources", isDirectory: true)
            let alternative = path.appendingPathComponent("Alternatives/000", isDirectory: true)
            try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: alternative, withIntermediateDirectories: true)
            try Data("plist".utf8).write(to: resources.appendingPathComponent("ProjectInformation.plist"))
            try Data("project".utf8).write(to: alternative.appendingPathComponent("ProjectData"))
        }
        return path.path
    }

    private static func routeCases(fixtures: Fixtures) -> [RouteCase] {
        [
            RouteCase(tool: "logic_transport", command: "play", params: [:], operation: "transport.play", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_transport", command: "stop", params: [:], operation: "transport.stop", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_transport", command: "record", params: [:], operation: "transport.record", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_transport", command: "pause", params: [:], operation: "transport.pause", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_transport", command: "rewind", params: [:], operation: "transport.rewind", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_transport", command: "fast_forward", params: [:], operation: "transport.fast_forward", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_transport", command: "rewind_continuous", params: [:], operation: "transport.rewind_continuous", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_transport", command: "fast_forward_continuous", params: [:], operation: "transport.fast_forward_continuous", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_transport", command: "toggle_cycle", params: [:], operation: "transport.toggle_cycle", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_transport", command: "toggle_metronome", params: [:], operation: "transport.toggle_metronome", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_transport", command: "set_tempo", params: ["tempo": .double(120)], operation: "transport.set_tempo", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_transport", command: "goto_position", params: ["bar": .int(1)], operation: "transport.goto_position", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_transport", command: "set_cycle_range", params: ["start": .int(1), "end": .int(2)], operation: "transport.set_cycle_range", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_transport", command: "toggle_count_in", params: [:], operation: "transport.toggle_count_in", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_transport", command: "toggle_autopunch", params: [:], operation: "transport.toggle_autopunch", destinations: [], invariant: .minimumV1),

            RouteCase(tool: "logic_tracks", command: "select", params: ["index": .int(0)], operation: "track.select", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_tracks", command: "create_audio", params: [:], operation: "track.create_audio", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_tracks", command: "create_instrument", params: [:], operation: "track.create_instrument", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_tracks", command: "create_drummer", params: [:], operation: "track.create_drummer", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_tracks", command: "create_external_midi", params: [:], operation: "track.create_external_midi", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_tracks", command: "delete", params: ["index": .int(2), "expected_name": .string("Bass")], operation: "track.delete", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_tracks", command: "duplicate", params: ["index": .int(2), "expected_name": .string("Bass")], operation: "track.duplicate", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_tracks", command: "rename", params: ["index": .int(0), "name": .string("HC Renamed")], operation: "track.rename", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_tracks", command: "mute", params: ["index": .int(0), "enabled": .bool(true)], operation: "track.set_mute", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_tracks", command: "solo", params: ["index": .int(0), "enabled": .bool(true)], operation: "track.set_solo", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_tracks", command: "arm", params: ["index": .int(0), "enabled": .bool(true)], operation: "track.set_arm", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_tracks", command: "set_input_monitoring", params: ["index": .int(2), "enabled": .bool(true), "expected_name": .string("Bass")], operation: "track.set_input_monitoring", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_tracks", command: "arm_only", params: ["index": .int(1)], operation: "track.arm_only", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_tracks", command: "set_automation", params: ["index": .int(0), "mode": .string("read")], operation: "track.set_automation", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_tracks", command: "set_instrument", params: ["index": .int(2), "path": .string("/Library/Application Support/Logic/Patches/Instrument/HC.patch"), "expected_name": .string("Bass")], operation: "track.set_instrument", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_tracks", command: "set_color_verified", params: ["target_ref": .string("trk_hc_missing"), "color": .int(73), "expected_before": .int(81), "confirmed": .bool(true), "save": .bool(true)], operation: "track.set_color_verified", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_tracks", command: "sort_verified", params: ["criterion": .string("track_name"), "expected_order": .array([.string("trk_hc_bass"), .string("trk_hc_kick")]), "confirmed": .bool(true)], operation: "track.sort_verified", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_tracks", command: "stack", params: ["action": .string("flatten"), "stack_index": .int(0)], operation: "track.stack", destinations: [], invariant: .minimumV1),

            RouteCase(tool: "logic_mixer", command: "set_volume", params: ["track": .int(0), "level_db": .string("-20.0")], operation: "mixer.set_volume", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_mixer", command: "set_pan", params: ["track": .int(0), "value": .double(0)], operation: "mixer.set_pan", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_mixer", command: "set_master_volume", params: ["level_db": .string("-20.0")], operation: "mixer.set_master_volume", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_mixer", command: "bank", params: ["direction": .string("right")], operation: "mixer.bank", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_mixer", command: "set_output_verified", params: ["track": .int(0), "destination": .object(["kind": .string("bus"), "number": .int(1)])], operation: "mixer.set_output_verified", destinations: [], invariant: .minimumV1),
            // execute supplies the actual issued physical reference so this
            // invariant reaches the routed envelope, not an early selector refusal.
            RouteCase(tool: "logic_mixer", command: "set_input_bus_verified", params: [
                "target_ref": .string("mix_hc_fixture"),
                "destination": .object(["kind": .string("bus"), "number": .int(1)]),
                "expected_current": .object(["kind": .string("bus"), "number": .int(256)]),
                "replace_existing": .bool(true)], operation: "mixer.set_input_bus_verified", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_mixer", command: "set_send_output_verified", params: [
                "target_ref": .string("mix_hc_fixture"), "ordinal": .int(1),
                "destination": .object(["kind": .string("physical"), "ports": .array([.int(3), .int(4)])]),
                "expected_current": .object(["kind": .string("stereo_output")]),
                "replace_existing": .bool(true)], operation: "mixer.set_send_output_verified", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_mixer", command: "set_send_bypass_verified", params: [
                "target_ref": .string("mix_hc_fixture"), "ordinal": .int(0),
                "bypassed": .bool(true), "expected_current": .bool(false)],
                operation: "mixer.set_send_bypass_verified", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_mixer", command: "set_send_level_verified", params: [
                "target_ref": .string("mix_hc_fixture"), "ordinal": .int(1),
                "level_db": .string("-6"), "expected_current": .string("-∞")],
                operation: "mixer.set_send_level_verified", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_mixer", command: "set_send_mode_verified", params: [
                "target_ref": .string("mix_hc_fixture"), "ordinal": .int(1),
                "mode": .string("pre_fader"), "expected_current": .string("post_fader")],
                operation: "mixer.set_send_mode_verified", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_mixer", command: "ensure_aux_bus_verified", params: ["track": .int(0)], operation: "mixer.ensure_aux_bus_verified", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_mixer", command: "remove_aux_bus_verified", params: ["receipt": .string("auxbus_none"), "confirmed": .bool(true)], operation: "mixer.remove_aux_bus_verified", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_mixer", command: "get_side_chain_verified", params: ["track": .int(0), "slot": .int(0), "plugin_name": .string("Compressor")], operation: "mixer.get_side_chain_verified", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_mixer", command: "set_side_chain_verified", params: ["track": .int(0), "slot": .int(0), "plugin_name": .string("Compressor"), "source": .object(["kind": .string("none")])], operation: "mixer.set_side_chain_verified", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_mixer", command: "insert_plugin", params: ["track": .int(0), "slot": .int(0), "plugin_name": .string("Gain"), "confirmed": .bool(true)], operation: "plugin.insert", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_mixer", command: "remove_plugin", params: ["track": .int(0), "slot": .int(0), "plugin_name": .string("Gain"), "confirmed": .bool(true)], operation: "plugin.remove", destinations: [], invariant: .minimumV1),

            RouteCase(
                tool: "logic_midi",
                command: "send_note",
                params: ["note": .int(60), "velocity": .int(100), "duration_ms": .int(1)],
                operation: "midi.send_note",
                destinations: [.coreMIDI],
                invariant: .midiStateB
            ),
            RouteCase(
                tool: "logic_midi",
                command: "send_note",
                params: ["note": .int(60), "velocity": .int(100), "duration_ms": .int(1), "port": .string("keycmd")],
                operation: "midi.send_note.keycmd",
                destinations: [.midiKeyCommands],
                invariant: .midiStateB
            ),
            RouteCase(
                tool: "logic_midi",
                command: "send_chord",
                params: ["notes": .array([.int(60), .int(64), .int(67)]), "velocity": .int(100), "duration_ms": .int(1)],
                operation: "midi.send_chord",
                destinations: [.coreMIDI],
                invariant: .midiStateB
            ),
            RouteCase(
                tool: "logic_midi",
                command: "send_chord",
                params: ["notes": .array([.int(60), .int(64), .int(67)]), "velocity": .int(100), "duration_ms": .int(1), "port": .string("keycmd")],
                operation: "midi.send_chord.keycmd",
                destinations: [.midiKeyCommands],
                invariant: .midiStateB
            ),
            RouteCase(
                tool: "logic_midi",
                command: "send_cc",
                params: ["controller": .int(7), "value": .int(100)],
                operation: "midi.send_cc",
                destinations: [.coreMIDI],
                invariant: .midiStateB
            ),
            RouteCase(
                tool: "logic_midi",
                command: "send_cc",
                params: ["controller": .int(7), "value": .int(100), "port": .string("keycmd")],
                operation: "midi.send_cc.keycmd",
                destinations: [.midiKeyCommands],
                invariant: .midiStateB
            ),
            RouteCase(
                tool: "logic_midi",
                command: "send_program_change",
                params: ["program": .int(10)],
                operation: "midi.send_program_change",
                destinations: [.coreMIDI],
                invariant: .midiStateB
            ),
            RouteCase(
                tool: "logic_midi",
                command: "send_program_change",
                params: ["program": .int(10), "port": .string("keycmd")],
                operation: "midi.send_program_change.keycmd",
                destinations: [.midiKeyCommands],
                invariant: .midiStateB
            ),
            RouteCase(
                tool: "logic_midi",
                command: "send_pitch_bend",
                params: ["value": .int(8192)],
                operation: "midi.send_pitch_bend",
                destinations: [.coreMIDI],
                invariant: .midiStateB
            ),
            RouteCase(
                tool: "logic_midi",
                command: "send_pitch_bend",
                params: ["value": .int(8192), "port": .string("keycmd")],
                operation: "midi.send_pitch_bend.keycmd",
                destinations: [.midiKeyCommands],
                invariant: .midiStateB
            ),
            RouteCase(
                tool: "logic_midi",
                command: "send_aftertouch",
                params: ["value": .int(64)],
                operation: "midi.send_aftertouch",
                destinations: [.coreMIDI],
                invariant: .midiStateB
            ),
            RouteCase(
                tool: "logic_midi",
                command: "send_aftertouch",
                params: ["value": .int(64), "port": .string("keycmd")],
                operation: "midi.send_aftertouch.keycmd",
                destinations: [.midiKeyCommands],
                invariant: .midiStateB
            ),
            RouteCase(
                tool: "logic_midi",
                command: "send_sysex",
                params: ["bytes": .array([.int(0xF0), .int(0x7F), .int(0x7F), .int(0x06), .int(0x02), .int(0xF7)])],
                operation: "midi.send_sysex",
                destinations: [.coreMIDI],
                invariant: .midiStateB
            ),
            RouteCase(
                tool: "logic_midi",
                command: "play_sequence",
                params: ["notes": .string("60,0,1,100,1")],
                operation: "midi.play_sequence",
                destinations: [.coreMIDI],
                invariant: .midiStateB
            ),
            RouteCase(
                tool: "logic_midi",
                command: "play_sequence",
                params: ["notes": .string("60,0,1,100,1"), "port": .string("keycmd")],
                operation: "midi.play_sequence.keycmd",
                destinations: [.midiKeyCommands],
                invariant: .midiStateB
            ),
            RouteCase(
                tool: "logic_midi",
                command: "create_virtual_port",
                params: ["name": .string("HC-Global-Port")],
                operation: "midi.create_virtual_port",
                destinations: [.coreMIDI],
                invariant: .midiStateB
            ),
            RouteCase(
                tool: "logic_midi",
                command: "step_input",
                params: ["note": .int(60), "duration": .string("1")],
                operation: "midi.step_input",
                destinations: [.coreMIDI],
                invariant: .midiStateB
            ),
            RouteCase(
                tool: "logic_midi",
                command: "mmc_play",
                params: [:],
                operation: "mmc.play",
                destinations: [.coreMIDI],
                invariant: .midiStateB
            ),
            RouteCase(
                tool: "logic_midi",
                command: "mmc_stop",
                params: [:],
                operation: "mmc.stop",
                destinations: [.coreMIDI],
                invariant: .midiStateB
            ),
            RouteCase(
                tool: "logic_midi",
                command: "mmc_record",
                params: [:],
                operation: "mmc.record_strobe",
                destinations: [.coreMIDI],
                invariant: .midiStateB
            ),
            RouteCase(
                tool: "logic_midi",
                command: "mmc_locate",
                params: ["time": .string("01:02:03:04")],
                operation: "mmc.locate",
                destinations: [.coreMIDI],
                invariant: .midiStateB
            ),
            RouteCase(
                tool: "logic_midi",
                command: "mmc_locate",
                params: ["bar": .int(1)],
                operation: "transport.goto_position",
                destinations: [.accessibility, .mcu, .cgEvent],
                invariant: .minimumV1
            ),

            RouteCase(tool: "logic_edit", command: "undo", params: [:], operation: "edit.undo", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_edit", command: "redo", params: [:], operation: "edit.redo", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_edit", command: "cut", params: [:], operation: "edit.cut", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_edit", command: "copy", params: [:], operation: "edit.copy", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_edit", command: "paste", params: [:], operation: "edit.paste", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_edit", command: "delete", params: [:], operation: "edit.delete", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_edit", command: "select_all", params: [:], operation: "edit.select_all", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_edit", command: "split", params: [:], operation: "edit.split", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_edit", command: "join", params: [:], operation: "edit.join", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_edit", command: "region_tempo", params: [:], operation: "edit.region_tempo", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_edit", command: "quantize", params: ["value": .string("1/16")], operation: "edit.quantize", destinations: [], invariant: .minimumV1),
            // #575: routes to the REGION channel rather than to an `edit.*` operation — the command
            // is an edit-family verb on the current selection, the implementation lives with the
            // other region readbacks.
            RouteCase(tool: "logic_midi", command: "export_track_midi", params: ["project_ref": .string("prj_00000000-0000-0000-0000-000000000001"), "target_ref": .string("trk_00000000-0000-0000-0000-000000000002"), "path": .string("/tmp/hc-track.mid")], operation: "midi.export_track_midi", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_midi", command: "read_track_notes", params: ["project_ref": .string("prj_00000000-0000-0000-0000-000000000001"), "target_ref": .string("trk_00000000-0000-0000-0000-000000000002")], operation: "midi.read_track_notes", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_midi", command: "transform_region",
                params: ["action": .string("apply"), "plan_ref": .string("plan_00000000-0000-0000-0000-000000000001"),
                         "save_project": .bool(true)],
                operation: "midi.transform_region", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_edit", command: "move_to_playhead", params: [:], operation: "region.move_to_playhead", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_edit", command: "rename_region", params: ["track": .int(0), "start_bar": .int(1), "current_name": .string("MIDI Region"), "name": .string("Verse"), "replace_existing": .bool(true)], operation: "region.rename", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_edit", command: "create_region", params: ["track": .int(0), "track_name": .string("Lyrics"), "start_bar": .int(5)], operation: "region.create", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_edit", command: "write_chord", params: ["bar": .int(5), "root": .string("D"), "quality": .string("major"), "bass": .string("F#")], operation: "chord.write", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_edit", command: "read_chords", params: [:], operation: "chord.read", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_edit", command: "bounce_in_place", params: [:], operation: "edit.bounce_in_place", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_edit", command: "normalize", params: [:], operation: "edit.normalize", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_edit", command: "duplicate", params: [:], operation: "edit.duplicate", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_edit", command: "toggle_step_input", params: [:], operation: "edit.toggle_step_input", destinations: [], invariant: .minimumV1),

            RouteCase(tool: "logic_navigate", command: "goto_bar", params: ["bar": .int(1)], operation: "transport.goto_position", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_navigate", command: "goto_marker", params: ["index": .int(0)], operation: "transport.goto_position", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_navigate", command: "capture_markers", params: [:], operation: "nav.capture_markers", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_navigate", command: "create_marker", params: ["name": .string("HC Marker")], operation: "nav.create_marker", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_navigate", command: "delete_marker", params: ["index": .int(0)], operation: "nav.delete_marker", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_navigate", command: "rename_marker", params: ["index": .int(0), "name": .string("HC Marker Renamed")], operation: "nav.rename_marker", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_navigate", command: "zoom_to_fit", params: [:], operation: "nav.zoom_to_fit", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_navigate", command: "set_zoom", params: ["level": .string("fit")], operation: "nav.zoom_to_fit", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_navigate", command: "toggle_view", params: ["view": .string("mixer")], operation: "view.toggle_mixer", destinations: [], invariant: .minimumV1),

            RouteCase(tool: "logic_project", command: "new", params: [:], operation: "project.new", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_project", command: "open", params: ["path": .string(fixtures.existingProjectPath), "confirmed": .bool(true)], operation: "project.open", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_project", command: "save", params: [:], operation: "project.save", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_project", command: "save_as", params: ["path": .string(fixtures.saveAsProjectPath), "confirmed": .bool(true)], operation: "project.save_as", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_project", command: "close", params: ["confirmed": .bool(true), "saving": .string("no")], operation: "project.close", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_project", command: "bounce", params: [:], operation: "project.bounce", destinations: [], invariant: .minimumV1),
            // #1906: a missing source is refused before Logic or any file is touched.
            RouteCase(tool: "logic_project", command: "offline_edit", params: ["source": .string("/nonexistent/lpm-1906.logicx"), "destination": .string("/nonexistent/lpm-1906-out.logicx"), "confirmed": .bool(true), "edits": .array([.object(["field": .string("tempo"), "value": .int(120)])])], operation: "project.offline_edit", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_project", command: "tempo_mode", params: ["mode": .string("adapt")], operation: "project.tempo_mode", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_project", command: "set_tempo_event", params: ["confirmed": .bool(false)], operation: "project.set_tempo_event", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_project", command: "cleanup_apply", params: ["step_id": .string("rename_duplicate_kick_0_1"), "confirmed": .bool(true), "names": .string("Kick L,Kick R")], operation: "project.cleanup_apply", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_project", command: "apply_session_repair", params: [:], operation: "project.apply_session_repair", destinations: [], invariant: .minimumV1),

            RouteCase(tool: "logic_system", command: "export_support_bundle", params: ["dir": .string(fixtures.supportBundlePath)], operation: "system.export_support_bundle", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_system", command: "saga_execute", params: [:], operation: "system.saga_execute", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_system", command: "saga_cancel", params: [:], operation: "system.saga_cancel", destinations: [], invariant: .minimumV1),

            RouteCase(tool: "logic_plugins", command: "set_param_verified", params: ["track": .int(0), "insert": .int(0), "plugin": .string("logic.stock.gain"), "param": .string("gain_db"), "value": .double(0), "unit": .string("dB"), "mode": .string("duplicate_applyback"), "project_expected_path": .string(fixtures.existingProjectPath)], operation: "plugin.set_param_verified", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_plugins", command: "set_eq_band_verified", params: ["track": .int(0), "insert": .int(0), "band": .string("Peak 1"), "parameter": .string("Frequency"), "value": .double(250), "unit": .string("raw_ax_value"), "mode": .string("duplicate_applyback"), "project_expected_path": .string(fixtures.existingProjectPath)], operation: "plugin.set_eq_band_verified", destinations: [], invariant: .minimumV1),
            // No insert reference is known here: both are refused before anything is read.
            RouteCase(tool: "logic_plugins", command: "apply_parameters_verified", params: [
                "target_ref": .string("ins_hc_fixture"), "idempotency_key": .string("hc"), "confirmed": .bool(true),
                "changes": .array([.object(["param": "ratio", "value": .double(4)])])],
                operation: "plugin.apply_parameters_verified", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_plugins", command: "undo_parameters_verified", params: [
                "target_ref": .string("ins_hc_fixture"), "idempotency_key": .string("hc")],
                operation: "plugin.undo_parameters_verified", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_plugins", command: "set_bypass_verified", params: [
                "target_ref": .string("mix_hc_fixture"), "slot": .int(0), "bypassed": .bool(true)],
                operation: "plugin.set_bypass_verified", destinations: [], invariant: .minimumV1),
            RouteCase(tool: "logic_plugins", command: "insert_verified", params: ["track": .int(2), "insert": .int(0), "plugin": .string("Gain"), "mode": .string("duplicate_applyback"), "project_expected_path": .string(fixtures.existingProjectPath), "expected_name": .string("Bass")], operation: "plugin.insert_verified", destinations: [], invariant: .minimumV1),
        ]
    }

    @Test("registry mutating commands match invariant specs")
    func registryMutatingCommandsMatchSpecs() throws {
        let projectPath = try Self.makeLogicProjectPath(create: true)
        defer { try? FileManager.default.removeItem(atPath: projectPath) }
        let saveAsPath = try Self.makeLogicProjectPath(create: false)
        let fixtures = Fixtures(
            existingProjectPath: projectPath,
            saveAsProjectPath: saveAsPath
        )
        let casesByTool = Dictionary(grouping: Self.routeCases(fixtures: fixtures), by: \.tool)
            .mapValues { Set($0.map(\.command)) }
        let allowlistByTool: [String: Set<String>] = Dictionary(grouping: Self.hcInvariantAllowlist) { entry in
            String(entry.split(separator: ".", maxSplits: 1)[0])
        }.mapValues { entries in
            Set(entries.compactMap { $0.split(separator: ".", maxSplits: 1).last.map(String.init) })
        }
        let registryMutations = Dictionary(grouping: OperationRegistry.specs.filter {
            $0.mutability == Mutability.`mutating`
        }, by: { $0.tool.rawValue }).mapValues { Set($0.map(\.command)) }
        let representedTools = Set(casesByTool.keys).union(allowlistByTool.keys)
        #expect(representedTools == Set(registryMutations.keys))
        for (tool, commandSet) in registryMutations {
            let represented = (casesByTool[tool] ?? []).union(allowlistByTool[tool] ?? [])
            #expect(
                represented == commandSet,
                "\(tool) invariant coverage drifted; missing=\(commandSet.subtracting(represented).sorted()) extra=\(represented.subtracting(commandSet).sorted())"
            )
        }
    }

    @Test("the retained Mixer repair is an actual verified HC route")
    func approvedRetainedMixerRepairRouteReturnsVerifiedHCJSON() async throws {
        let route = RouteCase(tool: "logic_project", command: "apply_session_repair", params: [:],
            operation: "project.apply_session_repair", destinations: [], invariant: .minimumV1)
        let result = try await Self.execute(route)
        let body = try #require(sharedJSONObject(sharedToolText(result)))
        #expect(body["state"] as? String == "A")
        let success = try #require(body["success"] as? Bool)
        let verified = try #require(body["verified"] as? Bool)
        #expect(success)
        #expect(verified)
        #expect(body["saga_state"] as? String == "completed")
    }

    @Test("logic_midi dispatcher route mapping matches RoutingTable destinations")
    func logicMIDIDispatcherRouteMappingMatchesRoutingTableDestinations() async throws {
        let projectPath = try Self.makeLogicProjectPath(create: true)
        defer { try? FileManager.default.removeItem(atPath: projectPath) }
        let fixtures = Fixtures(
            existingProjectPath: projectPath,
            saveAsProjectPath: try Self.makeLogicProjectPath(create: false)
        )
        for routeCase in Self.routeCases(fixtures: fixtures) where routeCase.tool == "logic_midi" {
            if routeCase.command == "transform_region" {
                // The dispatcher resolves the session plan before any editor write.
                #expect(ChannelRouter.routingTable[routeCase.operation] == nil)
                let result = try await Self.execute(routeCase)
                let body = try #require(sharedJSONObject(sharedToolText(result)))
                let failed = try #require(result.isError as Bool?)
                #expect(failed)
                #expect(body["error"] as? String == "stale_plan")
                #expect(body["state"] as? String == "B")
                for field in ["success", "verified", "write_attempted", "safe_to_retry"] {
                    let flag = try #require(body[field] as? Bool, "Missing boolean \(field)")
                    #expect(!flag)
                }
                continue
            }
            if ["export_track_midi", "read_track_notes"].contains(routeCase.command) {
                // These use the request-owned native provider, not ChannelRouter.
                #expect(ChannelRouter.routingTable[routeCase.operation] == nil)
                let result = try await Self.execute(routeCase)
                let body = try #require(sharedJSONObject(sharedToolText(result)))
                #expect(body["state"] as? String == "A")
                #expect(body["provider"] as? String == "native_whole_project_smf_export")
                continue
            }
            let destinations = try #require(ChannelRouter.routingTable[routeCase.operation])
            #expect(
                destinations == routeCase.destinations,
                "\(routeCase.command) -> \(routeCase.operation) destinations drifted: \(destinations)"
            )
            let router = ChannelRouter()
            let channels = Dictionary(uniqueKeysWithValues: ChannelID.allCases.map { id in
                (id, MockChannel(id: id))
            })
            for channel in channels.values {
                await router.register(channel)
            }
            let result = await MIDIDispatcher.handle(
                command: routeCase.command,
                params: routeCase.params,
                router: router,
                cache: StateCache()
            )
            let isError = try #require(result.isError as Bool?)
            #expect(!isError, "\(routeCase.command) failed before route assertion: \(sharedToolText(result))")
            let firstDestination = try #require(routeCase.destinations.first)
            let executedOps = await channels[firstDestination]?.executedOps ?? []
            if routeCase.command == "mmc_locate", let bar = routeCase.params["bar"]?.intValue {
                // Bar-based MMC locate shares goto_position's observed-effect
                // contract: it reads a live baseline, then performs exactly one
                // primary seek carrying the complete requested position.
                let seeks = executedOps.filter { $0.0 == routeCase.operation }
                #expect(seeks.count == 1, "mmc_locate bar must seek once")
                #expect(executedOps.first?.0 == "transport.get_state")
                #expect(executedOps.first?.1 == [:])
                #expect(seeks.first?.1 == ["position": "\(bar).1.1.1"])
                let mcu = try #require(channels[.mcu])
                #expect(await mcu.executedOps.isEmpty)
                continue
            }
            #expect(executedOps.count == 1, "\(routeCase.command) should execute exactly one primary route")
            #expect(executedOps.first?.0 == routeCase.operation)
        }
    }

    @Test("HC invariant allowlist ratchet")
    func hcInvariantAllowlistRatchet() {
        #expect(Self.hcInvariantAllowlist.count <= Self.hcInvariantAllowlistMaxCount)
        #expect(Self.hcInvariantAllowlist == Set([
            "logic_tracks.record_sequence",
            "logic_midi.import_file",
            "logic_project.export_run",
            "logic_project.export_resume",
            "logic_project.launch",
            "logic_project.quit",
            "logic_system.setup_arm_key",
            "logic_system.setup_control_surface",
            "logic_system.setup_midi_key_commands",
            "logic_system.dialog_respond",
        ]))
    }

    @Test("all mock-executable mutating routes return HC JSON")
    func all_mutating_routes_return_hc_json() async throws {
        // PRD-011: the support-bundle route case uses a temp path; point the
        // bundle root at the temp tree so containment accepts it.
        let rootKey = "LOGIC_MCP_SUPPORT_BUNDLE_ROOT_OVERRIDE"
        let previousRoot = getenv(rootKey).map { String(cString: $0) }
        setenv(rootKey, FileManager.default.temporaryDirectory.path, 1)
        defer {
            if let previousRoot { setenv(rootKey, previousRoot, 1) } else { unsetenv(rootKey) }
        }
        let projectPath = try Self.makeLogicProjectPath(create: true)
        defer { try? FileManager.default.removeItem(atPath: projectPath) }
        let fixtures = Fixtures(
            existingProjectPath: projectPath,
            saveAsProjectPath: try Self.makeLogicProjectPath(create: false)
        )
        for routeCase in Self.routeCases(fixtures: fixtures) {
            #expect(!Self.hcInvariantAllowlist.contains(routeCase.id))
            let result = try await Self.execute(routeCase)
            let text = sharedToolText(result)
            let object = try #require(sharedJSONObject(text), "\(routeCase.label) response must be a JSON object: \(text)")
            _ = try #require(object["success"] as? Bool, "\(routeCase.label) response must include boolean success: \(text)")
            let verified = try #require(object["verified"] as? Bool, "\(routeCase.label) response must include boolean verified: \(text)")
            let state = try #require(object["state"] as? String, "\(routeCase.label) response must include string state: \(text)")
            guard routeCase.invariant == .midiStateB else { continue }
            let isError = try #require(result.isError as Bool?)
            let success = try #require(object["success"] as? Bool)
            #expect(!isError, "\(routeCase.label) returned error: \(text)")
            #expect(success, "\(routeCase.label) must be a successful HC envelope")
            #expect(!verified, "\(routeCase.label) send-only route must remain unverified")
            #expect(state == "B", "\(routeCase.label) must carry state B")
        }
    }

    private static func execute(_ routeCase: RouteCase) async throws -> CallTool.Result {
        if routeCase.id == "logic_project.apply_session_repair" {
            return try await FeatureFlags.withAdr002TargetRefForTests(true) {
                try await FeatureFlags.withAdr004MutationSagaForTests(true) {
                    let fixture = try Issue971ApprovedMixerSagaTests.Fixture(showing: false)
                    await fixture.router.register(fixture.view.channel())
                    let plan = try await fixture.plan(desired: true)
                    let params = try fixture.applyParameters(plan, key: "hc-approved-mixer")
                    let result = try await fixture.callResult("apply_session_repair", params: params)
                    #expect(fixture.view.events.filter { $0 == "show_mixer" } == ["show_mixer"])
                    #expect(fixture.view.showing)
                    let body = try #require(sharedJSONObject(sharedToolText(result)))
                    let verified = try #require(body["verified"] as? Bool)
                    #expect(verified)
                    #expect(body["saga_state"] as? String == "completed")
                    return result
                }
            }
        }
        let router = routeCase.invariant == .midiStateB
            ? try await Self.hcMIDIRouter()
            : await Self.hcEnvelopeRouter()
        let cache = StateCache()
        await seedCache(cache)
        switch routeCase.tool {
        case "logic_transport":
            return await TransportDispatcher.handle(
                command: routeCase.command,
                params: routeCase.params,
                router: router,
                cache: cache,
                sleep: { _ in },
                // a continuous wind case must not leave the process-wide wind flag set for later stop tests
                windState: TransportWindState()
            )
        case "logic_tracks":
            var trackParams = routeCase.params
            let targetRegistry = TargetRegistry()
            if routeCase.command == "sort_verified" {
                let descriptors = [
                    TargetDescriptor(trackIndex: 2, trackName: "Bass"),
                    TargetDescriptor(trackIndex: 0, trackName: "Kick"),
                    TargetDescriptor(trackIndex: 1, trackName: "Kick"),
                ]
                var references: [TargetReference] = []
                for descriptor in descriptors {
                    references.append(await targetRegistry.bind(
                        kind: .track,
                        descriptor: descriptor,
                        fingerprint: descriptor.fingerprint
                    ))
                }
                trackParams["expected_order"] = .array(references.map { .string($0.rawValue) })
            }
            return await TrackDispatcher.handle(
                command: routeCase.command,
                params: trackParams,
                router: router,
                cache: cache,
                targetRegistry: targetRegistry,
                liveTrackNames: hcLiveTrackHeaders,
                liveTrackArms: hcLiveTrackArms
            )
        case "logic_mixer":
            if routeCase.command == "set_send_mode_verified" {
                let context = try await Issue965HeldSelectionAssociationTests().modeMetadataCapture()
                var params = routeCase.params
                params["target_ref"] = .string(context.reference)
                return await FeatureFlags.withAdr002TargetRefForTests(true) {
                    await MixerDispatcher.handle(command: routeCase.command, params: params,
                        router: router, cache: context.cache, targetRegistry: context.registry, verifiedGate: VerifiedOpGate())
                }
            }
            if routeCase.command == "set_input_bus_verified" || routeCase.command == "set_send_output_verified"
                || routeCase.command == "set_send_bypass_verified" || routeCase.command == "set_send_level_verified" {
                let fixture = try Issue291InputAssignmentTests.Fixture()
                let physicalCache = StateCache(), registry = TargetRegistry()
                let observationRouter = ChannelRouter()
                let channel = fixture.f.channel(logicOverride: fixture.runtime)
                await observationRouter.register(channel)
                let poller = StatePoller(axChannel: channel, cache: physicalCache,
                    runtime: .init(hasVisibleWindow: { true }, dialogPresent: { false }, blockingDialogInfo: { nil },
                        projectFileReader: .unavailable, keyboardFocus: { .notTextEditing }))
                #expect(await poller.refreshNow())
                let resource = try await ResourceHandlers.read(uri: "logic://mixer", cache: physicalCache,
                    router: observationRouter, targetRegistry: registry, fileReader: .unavailable)
                let rows = try #require(sharedJSONObject(sharedResourceText(resource))?["strips"] as? [[String: Any]])
                var physicalReference: String?
                for reference in rows.compactMap({ $0["mixer_strip_ref"] as? String }) {
                    if let held = await registry.resolve(.init(rawValue: reference))?.physicalMixerStrip,
                       CFEqual(held.strip, fixture.f.strips[0]) { physicalReference = reference }
                }
                var params = routeCase.params
                params["target_ref"] = .string(try #require(physicalReference))
                return await FeatureFlags.withAdr002TargetRefForTests(true) {
                    await MixerDispatcher.handle(command: routeCase.command, params: params,
                        router: router, cache: physicalCache, targetRegistry: registry, verifiedGate: VerifiedOpGate())
                }
            }
            return await MixerDispatcher.handle(command: routeCase.command, params: routeCase.params, router: router, cache: cache, sagaJournal: SagaJournal(), verifiedGate: VerifiedOpGate())
        case "logic_midi":
            if routeCase.command == "transform_region" {
                await cache.updateProject(ProjectInfo(name: "Fixture", filePath: "/tmp/Fixture.logicx"))
            }
            return await MIDIDispatcher.handle(command: routeCase.command, params: routeCase.params, router: router, cache: cache,
                trackFileExport: { _, _, _, _ in
                    // Envelope/dispatcher fixture, never native qualification.
                    let bytes = Data([0x4D,0x54,0x68,0x64,0,0,0,6,0,1,0,2,1,0xE0,
                        0x4D,0x54,0x72,0x6B,0,0,0,4,0,0xFF,0x2F,0,
                        0x4D,0x54,0x72,0x6B,0,0,0,12,0,0x90,60,100,1,0x80,60,0,0,0xFF,0x2F,0])
                    return .init(document: try SMFReader.parseDocument(bytes))
                })
        case "logic_edit":
            return await EditDispatcher.handle(command: routeCase.command, params: routeCase.params, router: router, cache: cache)
        case "logic_navigate":
            return await NavigateDispatcher.handle(command: routeCase.command, params: routeCase.params, router: router, cache: cache)
        case "logic_project":
            return await ProjectDispatcher.handle(
                command: routeCase.command,
                params: routeCase.params,
                router: router,
                cache: cache,
                projectFileReader: Self.headlessAuditFileReader
            )
        case "logic_system":
            return await SystemDispatcher.handle(
                command: routeCase.command,
                params: routeCase.params,
                router: router,
                cache: cache,
                supportBundleExporter: { directory, onFirstWrite in
                    await onFirstWrite()
                    return .init(directory: directory, files: [
                        .init(name: "manifest.json", sha256: String(repeating: "a", count: 64)),
                    ])
                }
            )
        case "logic_plugins":
            if routeCase.command == "set_bypass_verified" {
                let held = try await Issue1694InsertBypassTests.physicalMixerReference()
                var params = routeCase.params
                params["target_ref"] = .string(held.reference)
                return await FeatureFlags.withAdr002TargetRefForTests(true) {
                    await PluginsDispatcher.handle(verifiedGate: VerifiedOpGate(), command: routeCase.command,
                        params: params, router: router, cache: held.cache, targetRegistry: held.registry,
                        axRuntime: held.runtime)
                }
            }
            return await PluginsDispatcher.handle(verifiedGate: VerifiedOpGate(), command: routeCase.command, params: routeCase.params, router: router, cache: cache, liveTrackNames: hcLiveTrackHeaders)
        default:
            Issue.record("Unhandled HC invariant tool \(routeCase.tool)")
            return toolTextResult("Unhandled HC invariant tool \(routeCase.tool)", isError: true)
        }
    }

    /// PRD-007: LIVE header scan mirroring `seedCache`, including its duplicate
    /// "Kick" — the seed-set routes corroborate against this, not the cache.
    private static let hcLiveTrackHeaders: @Sendable () -> [Int: String]? = {
        [0: "Kick", 1: "Kick", 2: "Bass"]
    }

    /// #1704: the live per-row arm read `arm_only` decides from, mirroring `seedCache`.
    private static let hcLiveTrackArms: @Sendable () -> [AXLogicProElements.LiveArmRow]? = {
        [.init(name: "Kick", isArmed: true), .init(name: "Kick", isArmed: false),
         .init(name: "Bass", isArmed: false)]
    }

    private static func seedCache(_ cache: StateCache) async {
        await cache.updateDocumentState(true)
        await cache.updateTracks([
            TrackState(id: 0, name: "Kick", type: .audio, isArmed: true),
            TrackState(id: 1, name: "Kick", type: .audio),
            TrackState(id: 2, name: "Bass", type: .audio),
        ])
        await cache.updateMarkers([
            MarkerState(id: 0, name: "Intro", position: "1.1.1.1", positionSource: .parser),
        ])
        await cache.updateRegions([
            RegionState(
                id: "0:1:5:Kick",
                name: "Kick",
                trackIndex: 0,
                startPosition: "1 1 1 1",
                endPosition: "5 1 1 1",
                length: "4 0 0 0"
            ),
        ], complete: true)
    }

    private static func hcEnvelopeRouter() async -> ChannelRouter {
        let router = ChannelRouter()
        // The AX channel's own encoder writes this reading, so it carries the timestamp form the
        // server sends. A hand-typed `.000Z` decodes under `.iso8601` on macOS 26 but not on the
        // macos-15 CI runner, where pause's read then failed and it refused before writing.
        let transportReading = AccessibilityChannel.encodeResult(
            TransportState(lastUpdated: Date(timeIntervalSince1970: 1_781_835_462))
        )
        let markersJSON = """
        [{"id":0,"name":"Intro","position":"1.1.1.1","positionSource":"parser"}]
        """
        let verifiedResult = ChannelResult.success(HonestContract.encodeStateA())
        let defaultResult = ChannelResult.success(HonestContract.encodeStateB(reason: .readbackUnavailable))
        let results: [String: ChannelResult] = [
            "track.select": verifiedResult,
            "track.rename": verifiedResult,
            "track.set_arm": verifiedResult,
            "transport.get_state": transportReading,
            "nav.get_markers": .success(markersJSON),
        ]
        for id in ChannelID.allCases {
            await router.register(StaticResultChannel(id: id, results: results, defaultResult: defaultResult))
        }
        return router
    }

    private static func hcRouter() async throws -> ChannelRouter {
        try await hcMIDIRouter()
    }

    private static func hcMIDIRouter() async throws -> ChannelRouter {
        let router = ChannelRouter()
        await router.register(CoreMIDIChannel(
            engine: MockCoreMIDIEngine(),
            portManager: MockVirtualPortManager()
        ))
        let keycmd = MIDIKeyCommandsChannel(transport: MockKeyCmdTransport())
        try await keycmd.start()
        await router.register(keycmd)
        return router
    }

    private static let headlessAuditFileReader = LogicProjectFileReader.Runtime(
        currentDocumentPath: { nil },
        now: Date.init,
        readPlistData: { _ in nil },
        mtime: { _ in nil },
        sleep: { _ in }
    )
}
}
