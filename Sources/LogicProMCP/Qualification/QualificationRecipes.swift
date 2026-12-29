import ApplicationServices
import Foundation

/// The qualification recipes (#1697): one row per operation and optional case. Put the fixture in a state, call, read by another
/// path, undo, read again. `Scripts/livekit/recipe_runner.py` reads this very text and runs every row on the
/// running Logic; the release gate runs the rows whose readings the server itself offers (`gateRow`), and
/// `Scripts/release-qualify.sh` runs the others with that script on the same binary (`provedByRunner`).
///
/// A new operation costs one row here, and a reading in the runner when its value is new.
struct QualificationRecipe: Decodable, Equatable, Sendable {
    enum Value: Decodable, Equatable, Sendable {
        case bool(Bool), number(Double), text(String), list([Value]), object([String: Value])

        init(from decoder: Decoder) throws {
            let box = try decoder.singleValueContainer()
            if let value = try? box.decode(Bool.self) { self = .bool(value) }
            else if let value = try? box.decode(Double.self) { self = .number(value) }
            else if let value = try? box.decode(String.self) { self = .text(value) }
            else if let value = try? box.decode([Value].self) { self = .list(value) }
            else { self = .object(try box.decode([String: Value].self)) }
        }
    }

    struct Step: Decodable, Equatable, Sendable {
        var use: String?, regions: String?, call: String?, params: [String: Value]?
        /// Only for the script: a menu item it opens itself, a track's own mute button, and its own
        /// documents closed unsaved.
        var menu: [Value]?, mute: Int?, close: String?
    }

    enum Undo: Decodable, Equatable, Sendable {
        case edit, steps([Step])

        init(from decoder: Decoder) throws {
            let box = try decoder.singleValueContainer()
            if let word = try? box.decode(String.self) {
                guard word == "edit" else { throw DecodingError.dataCorruptedError(in: box, debugDescription: "undo is \"edit\" or steps") }
                self = .edit
            } else { self = .steps(try box.decode([Step].self)) }
        }
    }

    let op: String, params: [String: Value]?, state: String?, read: String, expect: [String: Value], undo: Undo
    /// The reading that says when the state made for this row is undone as well.
    let clean: String?
    let `case`: String?
    let locales: [String]?
    /// False leaves this row to the script. The gate takes at most one row per operation.
    let gate: Bool?

    /// Readings a run of the server can give by itself: every other one is Accessibility, a file or CoreMIDI.
    static let gateReadings: Set<String> = ["regions", "region_names", "tracks", "tracks_armed", "tracks_monitoring"]
    static let gateExpectations: Set<String> = ["delta", "adds", "removes", "equals", "differs"]
}

enum QualificationRecipes {
    struct Table: Decodable { let states: [String: [QualificationRecipe.Step]], recipes: [QualificationRecipe] }

    static let table: Table = {
        do { return try JSONDecoder().decode(Table.self, from: Data(json.utf8)) }
        catch { preconditionFailure("QualificationRecipes.json does not decode: \(error)") }
    }()

    /// The row the release gate runs for this operation, or nil.
    static func gateRow(for operation: OperationID) -> QualificationRecipe? { gateRows[operation] }

    /// The operations whose proof is the script's run in the same qualification. Such an operation needs no place on
    /// the NOT_QUALIFIED list; while it has one, the script does not demand its row.
    static func provedByRunner(_ operation: OperationID) -> Bool {
        // The gate has a dedicated selection and restore cycle outside gateRows.
        operation != .tracksSelect && runnerOperations.contains(operation) && gateRow(for: operation) == nil
    }

    private static let runnerOperations = Set(table.recipes.compactMap { OperationID(rawValue: $0.op) })

    private static let gateRows: [OperationID: QualificationRecipe] = Dictionary(uniqueKeysWithValues: table.recipes.compactMap { row in
        guard let id = OperationID(rawValue: row.op), row.gate != false, QualificationRecipe.gateReadings.contains(row.read), row.undo != .steps([]),
              Set(row.expect.keys).isSubset(of: QualificationRecipe.gateExpectations) else { return nil }
        return (id, row)
    })

    /// The compared part of one reading, as texts, so that rows compare whatever Logic calls them.
    static func values(_ reading: String, in envelope: [String: Any]) -> [String]? {
        guard let rows = envelope["data"] as? [[String: Any]] else { return nil }
        func each(_ value: ([String: Any]) -> String?) -> [String]? {
            let values = rows.map(value)
            return values.contains { $0 == nil } ? nil : values.compactMap { $0 }
        }
        func flagged(_ field: String) -> [String]? {
            let on = rows.filter { $0[field] as? Bool == true }.compactMap { ($0["id"] as? NSNumber)?.stringValue }
            return rows.contains { $0[field] as? Bool == nil } ? nil : on
        }
        switch reading {
        case "regions":
            return each { row in
                guard let name = row["name"] as? String, let track = row["trackIndex"] as? Int,
                      let from = row["startBar"] as? Int, let to = row["endBar"] as? Int else { return nil }
                return "\(track)|\(from)|\(to)|\(name)|\(row["rawHelp"] as? String ?? "")"
            }?.sorted()
        case "region_names": return each { $0["name"] as? String }?.sorted()
        case "tracks": return each { $0["name"] as? String }
        case "tracks_armed": return flagged("isArmed")
        case "tracks_monitoring": return flagged("isInputMonitoring")
        default: return nil
        }
    }

    /// Whether the reading moved as the row says. `resolve` fills in the names of this fixture.
    static func holds(_ expect: [String: QualificationRecipe.Value], before: [String], after: [String],
                      resolve: (QualificationRecipe.Value) -> QualificationRecipe.Value) -> Bool {
        func texts(_ value: QualificationRecipe.Value) -> [String] {
            switch resolve(value) {
            case .text(let text): [text]
            case .number(let number): [String(Int(number))]
            case .bool(let flag): [String(flag)]
            case .list(let list): list.flatMap(texts)
            case .object: []
            }
        }
        func missing(_ from: [String], _ to: [String]) -> [String] {
            var left = to
            return from.filter { value in left.firstIndex(of: value).map { left.remove(at: $0); return false } ?? true }
        }
        return before != after && expect.allSatisfy { kind, want in
            switch (kind, want) {
            case ("delta", .number(let by)): after.count - before.count == Int(by)
            case ("differs", .bool(let differs)): (before != after) == differs
            case ("equals", _): after == texts(want)
            case ("adds", _): missing(after, before).sorted() == texts(want).sorted()
            case ("removes", _): Set(texts(want)).isSubset(of: missing(before, after))
            default: false
            }
        }
    }

    // The runner takes the text between the two marks.
    // recipes:begin
    static let json = #"""
{
 "about": "One row per operation: put the fixture in a state, call, read by another path, undo, read again. recipe_runner.py runs it.",
 "states": {
  "tracks":          [{"call": "tracks.select", "params": {"index": 2}}],
  "cross_track":     [{"call": "tracks.select", "params": {"index": 2}}, {"regions": "first"}],
  "none_selected":   [{"call": "tracks.select", "params": {"index": 2}}, {"regions": "none"}],
  "region":          [{"call": "tracks.select", "params": {"index": "$region_track"}}, {"regions": "first"}],
  "region_cut_here": [{"use": "region"}, {"call": "transport.goto_position", "params": {"position": "1.3.1.1"}}],
  "region_halves":   [{"use": "region_cut_here"}, {"call": "edit.split"}, {"regions": "all"}],
  "region_copied":   [{"use": "region"}, {"call": "edit.copy"}, {"call": "transport.goto_position", "params": {"position": "5.1.1.1"}}],
  "region_deleted":  [{"use": "region"}, {"call": "edit.delete"}],
  "region_undone":   [{"use": "region_deleted"}, {"call": "edit.undo"}],
  "region_bar_5":    [{"use": "region"}, {"call": "transport.goto_position", "params": {"position": "5.1.1.1"}}],
  "duplicate_pair":  [{"call": "tracks.rename", "params": {"index": 0, "name": "RecipePair"}}, {"call": "tracks.rename", "params": {"index": 1, "name": "RecipePair"}}, {"call": "system.refresh_cache"}],
  "disk_library":    [{"call": "tracks.scan_library", "params": {"mode": "disk"}}],
  "midi_port":       [{"call": "midi.send_cc", "params": {"controller": 119, "value": 0}}],
  "surface_port":    [{"call": "mixer.bank", "params": {"direction": "left"}}],
  "track_3":         [{"call": "tracks.select", "params": {"index": 3}}, {"call": "transport.goto_position", "params": {"position": "9.1.1.1"}}],
  "stopped_track_3": [{"call": "transport.stop"}, {"call": "tracks.select", "params": {"index": 3}}, {"call": "transport.goto_position", "params": {"position": "5.1.1.1"}}],
  "bar_20":          [{"call": "transport.goto_position", "params": {"position": "20.1.1.1"}}],
  "bar_5":           [{"call": "transport.goto_position", "params": {"position": "5.1.1.1"}}],
  "free_bar":        [{"call": "transport.goto_position", "params": {"position": "$free_position"}}],
  "region_audio":    [{"use": "region"}, {"call": "edit.bounce_in_place"}, {"regions": "audio"}],
  "all_shown":       [{"use": "none_selected"}, {"call": "navigate.zoom_to_fit"}],
  "automation_read": [{"call": "tracks.set_automation", "params": {"index": 2, "mode": "read"}}],
  "marker":          [{"use": "free_bar"}, {"call": "navigate.create_marker"}],
  "marker_away":     [{"use": "marker"}, {"call": "transport.goto_position", "params": {"position": "3.1.1.1"}}],
  "library_shown":   [{"use": "tracks"}, {"call": "navigate.toggle_view", "params": {"view": "library"}}],
  "event_sequence":  [{"use": "region"}, {"call": "edit.rename_region", "params": {"track": "$region_track", "start_bar": 1, "current_name": "$region_name", "name": "Recipe original", "replace_existing": true}}, {"use": "sequence"}],
  "note_sequence":   [{"use": "region"}, {"call": "edit.rename_region", "params": {"track": "$region_track", "start_bar": 1, "current_name": "$region_name", "name": "Recipe original", "replace_existing": true}}, {"call": "tracks.record_sequence", "params": {"notes": "60,30,400,100;64,530,400,90", "bar": 1, "target_track": 2, "target_expected_name": "$track2"}}, {"regions": "new"}],
  "sequence":        [{"call": "tracks.record_sequence", "params": {"notes": "60,30,400,100;64,530,400,90", "bar": 9, "target_track": 2, "target_expected_name": "$track2"}}, {"regions": "new"}],
  "grid_notes":        [{"call": "tracks.record_sequence", "params": {"notes": "60,100,300,100;64,665,300,90", "bar": 9, "target_track": 2, "target_expected_name": "$track2"}}, {"regions": "new"}],
  "send":            [{"call": "mixer.set_send_output_verified", "params": {"target_ref": "$strip0", "ordinal": 0, "destination": {"kind": "stereo_output"}, "expected_current": {"kind": "no_send"}, "replace_existing": false}}],
  "bus_input":       [{"input_bus": 5}],
  "resume_seed":     [{"call": "project.export_run", "params": {"project": "$copy", "range": "cycle", "output_root": "$resume", "confirmed": true}}],
  "aux":             [{"send_bus": 5}],
  "return_made":     [{"call": "mixer.ensure_aux_bus_verified", "params": {"track": 0, "via": "send", "name": "Recipe return"}}],
  "compressor":      [{"call": "mixer.insert_plugin", "params": {"track": 0, "plugin_name": "Compressor", "slot": 1, "confirmed": true}}],
  "go_to_dialog":    [{"menu": ["navigateMenuBar", "goToMenuItem", 0]}],
  "muted_by_hand":   [{"mute": 0, "enabled": true}],
  "chord":           [{"call": "edit.write_chord", "params": {"bar": 3, "root": "C", "quality": "major"}}],
  "saga":            [{"call": "system.saga_execute", "params": {"steps": "$saga_steps", "idempotency_key": "$saga_key"}}],
  "no_document":     [{"close": "all"}],
  "logic_ended":     [{"call": "project.quit", "params": {"saving": "no", "confirmed": true}}],
  "second_open":     [{"call": "project.open", "params": {"path": "$second", "confirmed": true}}]
 },
 "recipes": [
  {"op": "edit.select_all", "state": "none_selected", "read": "regions_selected", "expect": {"equals": "$region_count"}, "undo": [{"regions": "none"}], "path": ["editMenuBar", "id:selectAll:"], "refuse": {"unknown": true}},
  {"op": "edit.split", "state": "region_cut_here", "read": "regions", "expect": {"delta": 1}, "undo": "edit", "refuse": {"state": "region_bar_5", "effect": "deselect_only_region"}, "path": ["editMenuBar", "editSplitMenuItem", "editSplitAtPlayheadMenuItem"], "moves": ["regions_selected"]},
  {"op": "edit.join", "state": "region_halves", "read": "regions", "expect": {"delta": -1}, "undo": "edit", "clean": "regions", "path": ["editMenuBar", "editBounceOrJoinMenuItem", "editJoinMenuItem"], "refuse": {"state": "none_selected"}, "moves": ["regions_selected"]},
  {"op": "edit.cut", "state": "region", "read": "regions", "expect": {"delta": -1}, "undo": "edit", "refuse": {"state": "none_selected"}, "path": ["editMenuBar", "id:cut:"], "moves": ["regions_selected"]},
  {"op": "edit.copy", "state": "region", "read": "clipboard", "expect": {"grows": true}, "undo": [], "path": ["editMenuBar", "id:copy:"], "refuse": {"state": "none_selected"}},
  {"op": "edit.paste", "state": "region_copied", "read": "pasted_regions", "expect": {"pasted": true}, "undo": "edit", "path": ["editMenuBar", "id:paste:"], "refuse": {"unknown": true}, "moves": ["regions_selected"]},
  {"op": "edit.delete", "state": "region", "read": "regions", "expect": {"delta": -1}, "undo": "edit", "refuse": {"state": "none_selected"}, "path": ["editMenuBar", "id:delete:"], "moves": ["regions_selected"]},
  {"op": "edit.duplicate", "params": {"scope": "selection"}, "state": "region", "read": "regions", "expect": {"delta": 1}, "undo": "edit", "refuse": {"params": {"scope": "nothing"}}, "path": ["editMenuBar", "editRepeatMenuItem"], "moves": ["regions_selected"]},
  {"op": "edit.undo", "state": "region_deleted", "read": "regions", "expect": {"delta": 1}, "undo": [], "path": ["editMenuBar", "id:undo:"], "refuse": {"unknown": true}, "moves": ["regions_selected"]},
  {"op": "edit.redo", "state": "region_undone", "read": "regions", "expect": {"delta": -1}, "undo": "edit", "path": ["editMenuBar", "id:redo:"], "refuse": {"unknown": true}, "moves": ["regions_selected"]},
  {"op": "edit.move_to_playhead", "state": "region_bar_5", "read": "regions", "expect": {"differs": true, "delta": 0}, "undo": "edit", "path": ["editMenuBar", "moveMenuItem", "toPlayheadMenuItem"], "refuse": {"state": "none_selected"}},
  {"op": "edit.rename_region", "params": {"track": "$region_track", "start_bar": 1, "current_name": "$region_name", "name": "Recipe region", "replace_existing": true}, "state": "region", "read": "region_names", "expect": {"adds": ["Recipe region"]}, "undo": "edit", "refuse": {"params": {"track": "$region_track", "start_bar": 1, "current_name": "$region_name", "name": "Recipe region"}}},
  {"op": "project.get_regions", "state": "tracks", "read": "region_names", "expect": {"reply_names": "regions"}, "undo": [], "refuse": {"unknown": true}},

  {"op": "tracks.select", "effect": "clear_only_region", "params": {"index": 0}, "state": "tracks", "read": "tracks_selected", "expect": {"equals": [0]}, "undo": [{"call": "tracks.select", "params": {"index": 2}}], "refuse": {"params": {"index": 99}}},
  {"op": "tracks.create_audio", "effect": "clear_only_region", "state": "tracks", "read": "tracks", "expect": {"delta": 1}, "undo": "edit", "path": ["trackMenuBar", "newAudioTrackMenuItem"], "refuse": {"unknown": true}, "moves": ["tracks_selected"]},
  {"op": "tracks.create_instrument", "effect": "clear_only_region", "state": "tracks", "read": "tracks", "expect": {"delta": 1}, "undo": "edit", "path": ["trackMenuBar", "newSoftwareInstrumentTrackMenuItem"], "refuse": {"unknown": true}, "moves": ["tracks_selected"]},
  {"op": "tracks.create_drummer", "state": "tracks", "read": "tracks", "expect": {"delta": 1}, "undo": "edit", "effect": "selected_session_player_region", "moves": ["mixer", "tracks_selected"], "path": ["trackMenuBar", "newSessionPlayerTrackMenuItem"], "refuse": {"unknown": true}},
  {"op": "tracks.create_external_midi", "effect": "clear_only_region", "state": "tracks", "read": "tracks", "expect": {"delta": 1}, "undo": "edit", "path": ["trackMenuBar", "newExternalMIDITrackMenuItem"], "refuse": {"unknown": true}, "moves": ["tracks_selected"]},
  {"op": "tracks.duplicate", "effect": "clear_only_region", "params": {"index": 1, "expected_name": "$track1"}, "state": "tracks", "read": "tracks", "expect": {"delta": 1}, "undo": "edit", "refuse": {"params": {"index": 1, "expected_name": "not its name"}}, "path": ["trackMenuBar", "trackOtherMenuItem", "newTrackWithDuplicateSettingsMenuItem"], "moves": ["tracks_selected"]},
  {"op": "tracks.delete", "effect": "clear_only_region", "params": {"index": 1, "expected_name": "$track1"}, "state": "tracks", "read": "tracks", "expect": {"delta": -1, "removes": ["$track1"]}, "undo": "edit", "refuse": {"params": {"index": 1, "expected_name": "not its name"}}, "path": ["trackMenuBar", "deleteTrackMenuItem"], "moves": ["tracks_selected"]},
  {"op": "tracks.stack", "params": {"action": "create", "kind": "folder", "indices": [0, 1]}, "gate": false, "state": "tracks", "read": "tracks", "expect": {"delta": -1, "removes": ["$track0", "$track1"]}, "undo": "edit", "path": ["trackMenuBar", "createTrackStackMenuItem"], "refuse": {"params": {"action": "create", "kind": "folder", "indices": [0, 99]}}, "moves": ["regions", "tracks_selected", "regions_selected"]},
  {"op": "tracks.arm_only", "params": {"index": 3}, "state": "tracks", "read": "tracks_armed", "expect": {"equals": [3]}, "undo": [{"call": "tracks.arm", "params": {"index": 3, "enabled": false}}], "refuse": {"params": {"index": 99}}, "moves": ["armed:3"]},
  {"op": "tracks.set_input_monitoring", "params": {"index": 0, "expected_name": "$track0", "enabled": true}, "state": "tracks", "read": "tracks_monitoring", "expect": {"adds": [0]}, "undo": [{"call": "tracks.set_input_monitoring", "params": {"index": 0, "expected_name": "$track0", "enabled": false}}], "refuse": {"params": {"index": 0, "expected_name": "not its name", "enabled": true}}, "moves": ["monitoring:0"]},
  {"op": "tracks.set_automation", "params": {"index": 2, "mode": "touch"}, "state": "automation_read", "read": "strip2.automation", "expect": {"equals": "touch"}, "undo": [{"call": "tracks.set_automation", "params": {"index": 2, "mode": "read"}}], "refuse": {"params": {"index": 2, "mode": "sideways"}}},

  {"op": "tracks.scan_library", "params": {"mode": "disk"}, "read": "patch_inventory", "expect": {"patch_inventory": true, "differs": false, "reply_says": {"source": "disk", "root.skippedDirectoryCount": 0}}, "undo": [], "refuse": {"params": {"mode": "panel"}}},
  {"op": "tracks.resolve_path", "state": "disk_library", "params": {"path": "Bass/Punchy Bottom"}, "read": "bass_patch", "expect": {"agrees": "matchedPath", "differs": false, "reply_says": {"exists": true, "kind": "leaf", "source": "disk", "loadable": true}}, "undo": [], "refuse": {"params": {"path": "Bass//Punchy Bottom"}, "report": {"exists": false, "source": "disk"}}},
  {"op": "tracks.set_instrument", "state": "tracks", "params": {"index": 2, "expected_name": "$track2", "path": "Bass/Punchy Bottom"}, "read": "instrument_patch", "expect": {"equals": "Punchy Bottom", "agrees": "observed_patch_name", "reply_says": {"state": "A", "browser_restored": true, "track": 2}}, "moves": ["name:2", "sliders:2"], "undo": "edit", "refuse": {"params": {"index": 2, "expected_name": "$track2", "path": "Bass/No Such Recipe Patch"}, "error": "path_not_in_library"}},
  {"op": "tracks.scan_plugin_presets", "params": {"mode": "disk", "plugin": "Compressor"}, "read": "compressor_presets", "expect": {"preset_inventory": true, "differs": false, "reply_says": {"state": "A", "complete": true, "source": "disk", "plugin": "Compressor"}}, "undo": [], "refuse": {"params": {"mode": "disk", "plugin": "No Such Recipe Plug-in"}, "error": "element_not_found"}},
  {"op": "navigate.create_marker", "case": "named", "gate": false, "params": {"name": "Recipe A"}, "read": "markers", "expect": {"adds": ["Recipe A"], "delta": 1}, "undo": "edit", "refuse": {"params": {"name": "two\nlines"}}, "effect": "clear_only_region", "state": "free_bar"},
  {"op": "navigate.create_marker", "state": "free_bar", "read": "marker_count", "expect": {"delta": 1}, "undo": "edit", "path": ["navigateMenuBar", "createMarkerMenuItem"], "refuse": {"params": {"name": "two\nlines"}}},
  {"op": "navigate.rename_marker", "effect": "clear_only_region", "params": {"index": "$marker_new", "name": "Recipe B"}, "state": "marker", "read": "markers", "expect": {"adds": ["Recipe B"], "delta": 0}, "undo": "edit", "clean": "marker_count", "refuse": {"params": {"index": 999, "name": "x"}}},
  {"op": "navigate.delete_marker", "params": {"index": "$marker_new"}, "state": "marker", "read": "marker_count", "expect": {"delta": -1}, "undo": "edit", "clean": "marker_count", "refuse": {"params": {"index": 999}}},
  {"op": "navigate.goto_marker", "params": {"index": "$marker_new"}, "state": "marker_away", "read": "bar", "expect": {"equals": "$free_bar"}, "undo": [{"call": "transport.goto_position", "params": {"position": "3.1.1.1"}}], "clean": "marker_count", "refuse": {"params": {"name": "no such marker"}}},
  {"op": "navigate.toggle_view", "case": "automation", "gate": false, "params": {"view": "automation"}, "read": "automation_visible", "expect": {"differs": true}, "undo": [{"call": "navigate.toggle_view", "params": {"view": "automation"}}], "refuse": {"params": {"view": "no such view"}}, "state": "tracks"},
  {"op": "navigate.toggle_view", "case": "step_editor", "gate": false, "params": {"view": "step_editor"}, "read": "step_editor_visible", "expect": {"differs": true}, "undo": [{"call": "navigate.toggle_view", "params": {"view": "step_editor"}}], "refuse": {"params": {"view": "no such view"}}, "state": "region"},
  {"op": "navigate.toggle_view", "case": "score", "gate": false, "params": {"view": "score"}, "read": "score_visible", "expect": {"differs": true}, "undo": [{"call": "navigate.toggle_view", "params": {"view": "score"}}], "refuse": {"params": {"view": "no such view"}}, "state": "region", "moves": ["mixer"]},
  {"op": "navigate.toggle_view", "params": {"view": "mixer"}, "read": "mixer_visible", "expect": {"differs": true}, "undo": [{"call": "navigate.toggle_view", "params": {"view": "mixer"}}], "refuse": {"params": {"view": "no such view"}}},

  {"op": "transport.toggle_autopunch", "read": "autopunch", "expect": {"flip": true, "reply_says": {"state": "A", "action": "axpress"}}, "undo": [{"call": "transport.toggle_autopunch"}], "refuse": {"state": "go_to_dialog", "error": "unsupported_state"}},
  {"op": "transport.rewind", "state": "bar_5", "read": "stopped_position", "expect": {"one_bar": -1}, "undo": [{"call": "transport.goto_position", "params": {"position": "5.1.1.1"}}], "refuse": {"unknown": true}},
  {"op": "transport.fast_forward", "state": "bar_5", "read": "stopped_position", "expect": {"one_bar": 1}, "undo": [{"call": "transport.goto_position", "params": {"position": "5.1.1.1"}}], "refuse": {"unknown": true}},

  {"op": "audio.analyze_file", "params": {"path": "$tone"}, "read": "tone", "expect": {"reply_contains": {"sample_rate": 44100, "channel_count": 1, "duration_seconds": 2.0}}, "undo": [], "refuse": {"params": {"path": "/no/such/file.wav"}}},
  {"op": "project.is_running", "read": "logic_running", "expect": {"reply_text": "true"}, "undo": [], "refuse": {"unknown": true}},
  {"op": "midi.create_virtual_port", "params": {"name": "Recipe port"}, "read": "midi_ports", "expect": {"includes": ["Recipe port"]}, "undo": [], "answers": "B", "refuse": {"params": {"port": "midi"}}},

  {"op": "navigate.zoom_to_fit", "state": "region", "read": "zoom", "expect": {"grows": true}, "undo": [{"regions": "none"}, {"call": "navigate.zoom_to_fit"}, {"regions": "first"}], "inverse": false, "refuse": {"unknown": true}},
  {"op": "navigate.set_zoom", "params": {"level": "8"}, "state": "all_shown", "read": "zoom", "expect": {"differs": true}, "undo": [{"call": "navigate.zoom_to_fit"}], "refuse": {"params": {"level": "11"}}},
  {"op": "edit.bounce_in_place", "state": "region", "read": "tracks", "expect": {"delta": 1}, "undo": "edit", "moves": ["regions", "tracks_selected", "regions_selected"], "refuse": {"state": "none_selected"}, "path": ["fileMenuBar", "bounceMenuItem", "bounceRegionsInPlaceMenuItem"]},
  {"op": "edit.normalize", "state": "region_audio", "read": "undo_title", "expect": {"differs": true}, "undo": [], "clean": "tracks", "refuse": {"state": "none_selected"}},
  {"op": "edit.toggle_step_input", "read": "windows", "expect": {"keyboard": true}, "undo": [{"call": "edit.toggle_step_input"}], "refuse": {"unknown": true}},

  {"op": "midi.step_input", "params": {"note": 60, "duration": 80}, "read": "timed_notes", "expect": {"note_ms": 80}, "undo": [], "answers": "B", "refuse": {"params": {"note": 60, "duration": 0}}},
  {"op": "midi.send_note", "params": {"note": 60, "velocity": 64, "duration_ms": 50}, "read": "midi_in", "expect": {"adds": ["903C40", "803C00"]}, "undo": [], "answers": "B", "refuse": {"params": {"note": 200}}},
  {"op": "midi.send_chord", "params": {"notes": [60, 64], "velocity": 64, "duration_ms": 50}, "read": "midi_in", "expect": {"adds": ["903C40", "904040", "803C00", "804000"]}, "undo": [], "answers": "B", "refuse": {"params": {"notes": [200]}}},
  {"op": "midi.send_cc", "params": {"controller": 20, "value": 99, "channel": 2}, "read": "midi_in", "expect": {"adds": ["B11463"]}, "undo": [], "answers": "B", "refuse": {"params": {"controller": 20, "value": 200}}},
  {"op": "midi.send_program_change", "params": {"program": 7}, "read": "midi_in", "expect": {"adds": ["C007"]}, "undo": [], "answers": "B", "refuse": {"params": {"program": 128}}},
  {"op": "midi.send_pitch_bend", "params": {"signed_value": 0}, "read": "midi_in", "expect": {"adds": ["E00040"]}, "undo": [], "answers": "B", "refuse": {"params": {"value": 99999}}},
  {"op": "midi.send_aftertouch", "params": {"value": 33}, "read": "midi_in", "expect": {"adds": ["D021"]}, "undo": [], "answers": "B", "refuse": {"params": {"value": 200}}},
  {"op": "midi.send_sysex", "params": {"bytes": "F0 7D 01 02 F7"}, "read": "midi_in", "expect": {"adds": ["F07D0102F7"]}, "undo": [], "answers": "B", "refuse": {"params": {"bytes": "7D 01"}}},
  {"op": "midi.play_sequence", "params": {"notes": "60,0,50,64;62,100,50,64"}, "read": "midi_in", "expect": {"adds": ["903C40", "803C00", "903E40", "803E00"]}, "undo": [], "answers": "B", "refuse": {"params": {"notes": "200,0,50"}}},

  {"op": "project.save", "params": {"path": "$copy"}, "state": "tracks", "read": "project_bytes", "expect": {"differs": true}, "undo": [], "refuse": {"params": {"path": "/no/such/project.logicx"}}},

  {"op": "transport.record", "effect": "arm_selected_track_3", "state": "track_3", "read": "recording", "expect": {"equals": true}, "undo": [{"call": "transport.stop"}], "refuse": {"unknown": true}},
  {"op": "transport.rewind_continuous", "state": "bar_20", "read": "bar", "expect": {"differs": true}, "undo": [{"call": "transport.stop"}], "inverse": false, "answers": "B", "refuse": {"unknown": true}},
  {"op": "transport.fast_forward_continuous", "read": "bar", "expect": {"grows": true}, "undo": [{"call": "transport.stop"}], "inverse": false, "answers": "B", "refuse": {"unknown": true}},
  {"op": "midi.mmc_play", "read": "midi_in", "expect": {"adds": ["F07F7F0602F7"]}, "undo": [{"call": "transport.stop"}], "inverse": false, "answers": "B", "refuse": {"params": {"port": "midi"}}},
  {"op": "midi.mmc_stop", "read": "midi_in", "expect": {"adds": ["F07F7F0601F7"]}, "undo": [], "answers": "B", "refuse": {"params": {"port": "midi"}}},
  {"op": "system.help", "params": {"category": "transport"}, "read": "logic_running", "expect": {"reply_text": "goto_position"}, "undo": [], "refuse": {"params": {"category": "no_such_category"}}},
  {"op": "midi.mmc_record", "state": "stopped_track_3", "read": "midi_in", "expect": {"includes": ["F07F7F0606F7"]}, "undo": [{"call": "transport.stop"}], "inverse": false, "answers": "B", "refuse": {"params": {"port": "midi"}}},
  {"op": "midi.mmc_locate", "params": {"bar": 7}, "state": "bar_5", "read": "bar", "expect": {"equals": 7}, "undo": [{"call": "transport.goto_position", "params": {"position": "5.1.1.1"}}], "refuse": {"params": {"bar": 0}}},
  {"op": "navigate.capture_markers", "read": "markers", "expect": {"reply_has_all": true, "reply_names": "markers", "differs": false}, "undo": [], "refuse": {"unknown": true}},

  {"op": "audio.analyze_spectrum", "params": {"path": "$tone"}, "read": "tone", "expect": {"near": {"frequencyPeaks.0.frequency_hz": [1000, 60], "sampleRate": [44100, 0], "durationSeconds": [2, 0.05]}}, "undo": [], "refuse": {"params": {"path": "/no/such/file.wav"}}},
  {"op": "audio.compare_spectra", "params": {"before_path": "$tone", "after_path": "$tone2", "comparison_mode": "dominant_peak"}, "read": "tone", "expect": {"near": {"dominantPeakComparison.beforeHz": [1000, 60], "dominantPeakComparison.afterHz": [3000, 180], "dominantPeakComparison.deltaHz": [2000, 200]}}, "undo": [], "refuse": {"params": {"before_path": "$tone", "after_path": "/no/such/file.wav"}}},
  {"op": "audio.recommend_eq", "params": {"path": "$resonant"}, "read": "resonant", "expect": {"is": 9000, "strongest": {"bands": ["gainDb", "centerHz", 2500, 200]}, "below": {"bands.0.gainDb": 0}}, "undo": [], "refuse": {"params": {"path": "/no/such/file.wav"}}},

  {"op": "audio.recommend_compressor", "params": {"path": "$uneven"}, "read": "levels", "expect": {"grows_with": "changes"}, "undo": [], "refuse": {"params": {"path": "/no/such/file.wav"}}},

  {"op": "system.health", "read": "logic_version", "expect": {"agrees": "logic_pro_version"}, "undo": [], "refuse": {"unknown": true}},
  {"op": "system.permissions", "read": "permission_lines", "expect": {"reply_lines": true}, "undo": [], "refuse": {"unknown": true}},
  {"op": "system.refresh_cache", "state": "muted_by_hand", "read": "refresh", "expect": {"refresh": true}, "undo": [{"mute": 0, "enabled": false}], "inverse": false, "refuse": {"unknown": true}},
  {"op": "system.list_recent_traces", "state": "region", "read": "last_trace", "expect": {"reply_has_all": true}, "undo": [], "refuse": {"params": {"limit": "many"}}},
  {"op": "system.get_trace", "params": {"trace_id": "$trace"}, "state": "region", "read": "trace_subject", "expect": {"agrees": "operation_id"}, "undo": [], "refuse": {"params": {"trace_id": "lpmcp_00000000-0000-0000-0000-000000000000"}}},
  {"op": "system.clear_traces", "params": {"confirmed": true}, "state": "region", "read": "trace_count", "expect": {"is": 0}, "undo": [], "refuse": {"params": {}}},
  {"op": "system.dialog_state", "state": "go_to_dialog", "read": "dialog", "expect": {"agrees": "title", "reply_says": {"open": true}}, "undo": [{"menu": ["cancel"]}], "inverse": false, "refuse": {"unknown": true}},
  {"op": "system.dialog_respond", "params": {"dialog_ref": "$dialog", "button": "cancel"}, "state": "go_to_dialog", "read": "dialog", "expect": {"is": ""}, "undo": [], "refuse": {"params": {"dialog_ref": "dlg_none", "button": "cancel"}}},
  {"op": "system.saga_preflight", "params": {"steps": "$saga_steps", "idempotency_key": "$saga_key"}, "read": "mutes", "expect": {"is": [], "reply_says": {"ok": true, "writes_performed": 0}}, "undo": [], "refuse": {"params": {"steps": [], "idempotency_key": "none"}, "report": {"ok": false, "issues": [{"code": "empty_plan"}], "writes_performed": 0}}},
  {"op": "tracks.mute", "case": "2set", "gate": false, "params": {"index": 1, "enabled": true}, "read": "korean_mute", "expect": {"equals": [true, "$korean"]}, "undo": [{"call": "tracks.mute", "params": {"index": 1, "enabled": false}}], "refuse": {"params": {"index": 999, "enabled": true}}, "moves": ["mute:1"]},
  {"op": "tracks.solo", "case": "2set", "gate": false, "params": {"index": 1, "enabled": true}, "read": "korean_solo", "expect": {"equals": [true, "$korean"]}, "undo": [{"call": "tracks.solo", "params": {"index": 1, "enabled": false}}], "refuse": {"params": {"index": 999, "enabled": true}}, "moves": ["solo:1"]},
  {"op": "system.saga_execute", "params": {"steps": "$saga_steps", "idempotency_key": "$saga_key"}, "read": "mutes", "expect": {"adds": [1]}, "undo": [{"call": "tracks.mute", "params": {"index": 1, "enabled": false}}], "refuse": {"params": {"steps": [], "idempotency_key": "none"}}, "moves": ["mute:1"]},
  {"op": "system.saga_status", "params": {"idempotency_key": "$saga_last"}, "state": "saga", "read": "mutes", "expect": {"is": [1], "reply_says": {"record.status": "completed"}}, "undo": [{"call": "tracks.mute", "params": {"index": 1, "enabled": false}}], "inverse": false, "refuse": {"params": {"idempotency_key": "never started"}}},
  {"op": "system.saga_cancel", "params": {"idempotency_key": "$saga_key"}, "read": "mutes", "expect": {"removes": [1], "is": [], "reply_says": {"verified": true, "state": "A", "status": "cancelled", "idempotency_key": "$saga_last"}}, "undo": [], "refuse": {"params": {"idempotency_key": "never started"}}, "moves": ["mute:1"]},

  {"op": "project.audit", "state": "tracks", "read": "project_facts", "expect": {"agrees": "project", "no_blocker": true}, "undo": [], "refuse": {"unknown": true}},
  {"op": "project.cleanup_apply", "state": "duplicate_pair", "params": {"step_id": "$cleanup_step", "confirmed": true, "names": "$cleanup_names"}, "read": "tracks", "expect": {"equals": "$cleanup_original", "reply_says": {"state": "A", "target_track_indices": [0, 1], "step_id": "$cleanup_step"}}, "moves": ["name:0", "name:1"], "undo": [], "refuse": {"params": {"step_id": "$cleanup_step", "confirmed": false, "names": "$cleanup_names"}}},
  {"op": "project.cleanup_plan", "state": "tracks", "read": "tracks", "expect": {"reply_says": {"read_only": true, "requires_plan_confirmation": true}, "is": ["$track0", "$track1", "$track2", "$track3"]}, "undo": [], "refuse": {"unknown": true}},
  {"op": "project.inspect_session", "params": {"allow_ui_navigation": true}, "state": "tracks", "read": "population", "expect": {"population": true}, "undo": [], "refuse": {"params": {"snapshot_id": "unknown", "scope": "selection"}}},
  {"op": "project.organize_plan", "params": {"snapshot_id": "$snapshot", "overrides": [{"target_ref": "$organize_ref", "name": "Recipe Voice"}]}, "read": "tracks", "expect": {"organize": "$organize_expect", "differs": false}, "undo": [], "refuse": {"params": {"snapshot_id": "unknown"}, "error": "stale_snapshot"}},
  {"op": "project.plan_session_repair", "params": {"snapshot_id": "$snapshot", "policy": "$repair_policy"}, "read": "mixer_visible", "expect": {"mixer_plan": "$repair_request", "differs": false}, "undo": [], "refuse": {"params": {"snapshot_id": "unknown", "policy": "$repair_policy"}, "error": "stale_snapshot"}},
  {"op": "project.apply_session_repair", "params": {"plan_id": "$plan_id", "digest": "$plan_digest", "confirmed": true, "idempotency_key": "$saga_key"}, "read": "mixer_visible", "expect": {"differs": true, "reply_says": {"saga_state": "completed", "verified": true}}, "undo": [{"call": "navigate.toggle_view", "params": {"view": "mixer"}}], "refuse": {"params": {"plan_id": "$plan_id", "digest": "$plan_digest", "confirmed": false, "idempotency_key": "$saga_key"}, "error": "invalid_params"}},
  {"op": "project.export_plan", "params": {"project": "$copy", "output_root": "$bounces"}, "read": "bounced", "expect": {"is": [], "reply_says": {"projects.0.project_path": "$copy", "status": "planned"}}, "undo": [], "refuse": {"params": {"project": "/no/such/project.logicx", "output_root": "$bounces"}, "report": {"status": "degraded", "execution_mode": "dry_run_only", "project_count": 1, "projects.0.project_path": "/no/such/project.logicx", "projects.0.validation_status": "invalid", "projects.0.validation_issues": ["project_path_not_found"]}}},

  {"op": "tracks.record_sequence", "page": true, "params": {"notes": "60,0,500,100;64,500,500,90", "bar": 9, "target_track": 2, "target_expected_name": "$track2"}, "state": "tracks", "read": "notes2", "expect": {"adds": [[32.0, 60, 100, 1.0], [33.0, 64, 90, 1.0]]}, "undo": "edit", "moves": ["regions", "regions_selected"], "refuse": {"params": {"notes": "200,0,50", "bar": 9}}},
  {"op": "midi.import_file", "gate": false, "params": {"path": "$midi_in"}, "state": "tracks", "read": "region_names", "expect": {"delta": 2, "reply_says": {"tracks_in_file": 2, "notes_in_file": 3}}, "undo": "edit", "moves": ["tracks", "regions", "tracks_selected", "regions_selected"], "refuse": {"params": {"path": "$tone"}}},
  {"op": "midi.export_track_midi", "page": true, "params": {"project_ref": "$project_ref", "target_ref": "$track_ref2", "path": "$midi_out"}, "state": "sequence", "read": "exported", "expect": {"adds": [[32.06, 60, 100, 0.8], [33.06, 64, 90, 0.8]]}, "undo": [], "clean": "regions", "refuse": {"params": {"project_ref": "$project_ref", "target_ref": "trk_none", "path": "$midi_out"}}},
  {"op": "midi.read_track_notes", "page": true, "params": {"project_ref": "$project_ref", "target_ref": "$track_ref2"}, "state": "sequence", "read": "notes2", "expect": {"reply_notes": true}, "undo": [], "clean": "regions", "refuse": {"params": {"project_ref": "$project_ref", "target_ref": "trk_none"}}},
  {"op": "midi.read_region_events", "params": {"region_ref": "$region_ref"}, "page": true, "state": "event_sequence", "read": "notes2", "answers": "B", "expect": {"reply_pitches": true, "reply_says": {"state": "B", "verified": false, "reason": "timing_and_traversal_unproven", "event_list_owner_proven": true, "observed_rows_content_stable": true, "selected_region_observation.track_index": 2}}, "undo": [], "clean": "regions", "refuse": {"params": {"region_ref": "rgn_none"}}},
  {"op": "midi.read_selected_region_events", "page": true, "state": "event_sequence", "read": "notes2", "answers": "B", "expect": {"reply_pitches": true, "reply_says": {"state": "B", "verified": false, "reason": "timing_and_traversal_unproven", "event_list_owner_proven": true, "observed_rows_content_stable": true, "selected_region_observation.track_index": 2}}, "undo": [], "clean": "regions", "refuse": {"state": "none_selected"}},
  {"op": "midi.transform_region", "params": {"action": "apply", "plan_ref": "$note_plan", "save_project": true}, "page": true, "state": "note_sequence", "read": "notes2", "expect": {"equals": [[0.06, 60, 90, 0.8], [1.06, 64, 90, 0.8]], "reply_says": {"state": "A", "verified": true, "phase": "applied"}}, "undo": [{"call": "midi.transform_region", "params": {"action": "compensate", "plan_ref": "$note_plan", "save_project": true}}], "clean": "regions", "refuse": {"params": {"action": "apply", "plan_ref": "plan_none", "save_project": true}}},
  {"op": "edit.quantize", "locales": ["en-US", "ko-KR"], "case": "1/16T", "gate": false, "params": {"value": "1/16T"}, "read": "notes2", "expect": {"adds": [[32.167, 60, 100, 0.6], [33.333, 64, 90, 0.6]], "delta": 0}, "undo": "edit", "refuse": {"params": {"value": "1/5"}}, "state": "grid_notes", "page": true, "clean": "regions", "moves": ["regions"]},
  {"op": "edit.quantize", "locales": ["en-US", "ko-KR"], "case": "1/8T", "gate": false, "params": {"value": "1/8T"}, "read": "notes2", "expect": {"adds": [[32.333, 60, 100, 0.6], [33.333, 64, 90, 0.6]], "delta": 0}, "undo": "edit", "refuse": {"params": {"value": "1/5"}}, "state": "grid_notes", "page": true, "clean": "regions", "moves": ["regions"]},
  {"op": "edit.quantize", "locales": ["en-US", "ko-KR"], "case": "1/4T", "gate": false, "params": {"value": "1/4T"}, "read": "notes2", "expect": {"adds": [[32, 60, 100, 0.6], [33.333, 64, 90, 0.6]], "delta": 0}, "undo": "edit", "refuse": {"params": {"value": "1/5"}}, "state": "grid_notes", "page": true, "clean": "regions", "moves": ["regions"]},
  {"op": "edit.quantize", "locales": ["en-US", "ko-KR"], "case": "1/64", "gate": false, "params": {"value": "1/64"}, "read": "notes2", "expect": {"adds": [[32.188, 60, 100, 0.6], [33.312, 64, 90, 0.6]], "delta": 0}, "undo": "edit", "refuse": {"params": {"value": "1/5"}}, "state": "grid_notes", "page": true, "clean": "regions", "moves": ["regions"]},
  {"op": "edit.quantize", "locales": ["en-US", "ko-KR"], "case": "1/32", "gate": false, "params": {"value": "1/32"}, "read": "notes2", "expect": {"adds": [[32.25, 60, 100, 0.6], [33.375, 64, 90, 0.6]], "delta": 0}, "undo": "edit", "refuse": {"params": {"value": "1/5"}}, "state": "grid_notes", "page": true, "clean": "regions", "moves": ["regions"]},
  {"op": "edit.quantize", "locales": ["en-US", "ko-KR"], "case": "1/16", "gate": false, "params": {"value": "1/16"}, "read": "notes2", "expect": {"adds": [[32.25, 60, 100, 0.6], [33.25, 64, 90, 0.6]], "delta": 0}, "undo": "edit", "refuse": {"params": {"value": "1/5"}}, "state": "grid_notes", "page": true, "clean": "regions", "moves": ["regions"]},
  {"op": "edit.quantize", "locales": ["en-US", "ko-KR"], "case": "1/8", "gate": false, "params": {"value": "1/8"}, "read": "notes2", "expect": {"adds": [[32, 60, 100, 0.6], [33.5, 64, 90, 0.6]], "delta": 0}, "undo": "edit", "refuse": {"params": {"value": "1/5"}}, "state": "grid_notes", "page": true, "clean": "regions", "moves": ["regions"]},
  {"op": "edit.quantize", "locales": ["en-US", "ko-KR"], "case": "1/2", "gate": false, "params": {"value": "1/2"}, "read": "notes2", "expect": {"adds": [[32, 60, 100, 0.6], [34, 64, 90, 0.6]], "delta": 0}, "undo": "edit", "refuse": {"params": {"value": "1/5"}}, "state": "grid_notes", "page": true, "clean": "regions", "moves": ["regions"]},
  {"op": "edit.quantize", "locales": ["en-US", "ko-KR"], "case": "1/1", "gate": false, "params": {"value": "1/1"}, "read": "notes2", "expect": {"adds": [[32, 60, 100, 0.6], [32, 64, 90, 0.6]], "delta": 0}, "undo": "edit", "refuse": {"params": {"value": "1/5"}}, "state": "grid_notes", "page": true, "clean": "regions", "moves": ["regions"]},
  {"op": "edit.quantize", "case": "grid labels", "locales": ["ja-JP", "de-DE", "es-ES", "fr-FR", "it-IT", "pt-BR", "zh-CN", "zh-TW"], "gate": false, "state": "region", "read": "regions_selected", "expect": {"is": 1, "differs": false}, "undo": [], "refuse": {"params": {"value": "1/5"}}},
  {"op": "edit.quantize", "page": true, "params": {"value": "1/4"}, "state": "sequence", "read": "notes2", "expect": {"adds": [[32.0, 60, 100, 0.8], [33.0, 64, 90, 0.8]]}, "undo": "edit", "clean": "regions", "moves": ["regions"], "refuse": {"params": {"value": "1/5"}}},
  {"op": "edit.create_region", "gate": false, "params": {"track": 2, "track_name": "$track2", "start_bar": 7, "name": "Recipe made"}, "state": "tracks", "read": "region_names", "expect": {"adds": ["Recipe made"]}, "undo": "edit", "refuse": {"params": {"track": 2, "track_name": "not its name", "start_bar": 7}}, "moves": ["regions_selected"]},
  {"op": "edit.write_chord", "params": {"bar": 3, "beat": 3, "root": "D", "quality": "major", "bass": "F#"}, "state": "chord", "clean": "chords", "read": "chords", "expect": {"equals": [[3, 1, "c major"], [3, 3, "d major/f sharp"]], "delta": 1}, "undo": "edit", "refuse": {"params": {"bar": 3, "root": "H", "quality": "major"}}},
  {"op": "edit.read_chords", "state": "chord", "read": "chords", "expect": {"is": [[3, 1, "c major"]], "chord_reply": true}, "undo": [], "clean": "chords", "refuse": {"unknown": true}},

  {"op": "mixer.bank", "state": "surface_port", "params": {"direction": "left"}, "read": "surface_out", "expect": {"includes": ["MCU:902E7F"]}, "undo": [], "answers": "B", "refuse": {"params": {"direction": "up"}}},
  {"op": "mixer.set_master_volume", "params": {"level_db": "-6.0"}, "read": "master", "expect": {"equals": -6.0}, "undo": [{"call": "mixer.set_master_volume", "params": {"level_db": "0.0"}}], "refuse": {"params": {"level_db": "7.0"}}},
  {"op": "mixer.get_output_verified", "params": {"target_ref": "$output0"}, "read": "strip0.output", "expect": {"agrees": "current_output"}, "undo": [], "refuse": {"params": {"target_ref": "mix_none"}}},
  {"op": "mixer.set_output_verified", "effect": "clear_only_region", "params": {"target_ref": "$output0", "destination": {"kind": "bus", "number": 5}, "expected_current": {"kind": "stereo_output"}}, "state": "aux", "clean": "aux_setup", "read": "bus_output", "expect": {"equals": {"kind": "bus", "number": 5}}, "undo": [{"call": "mixer.set_output_verified", "params": {"target_ref": "$output0", "destination": {"kind": "stereo_output"}, "expected_current": {"kind": "bus", "number": 5}}}], "refuse": {"params": {"target_ref": "$output0", "destination": {"kind": "bus", "number": 6}, "expected_current": {"kind": "bus", "number": 9}}}},
  {"op": "mixer.get_input_bus_verified", "effect": "clear_only_region", "params": {"target_ref": "$strip0"}, "state": "bus_input", "clean": "input_setup", "read": "strip0.input", "expect": {"agrees": "current_input", "is": {"kind": "bus", "number": 5}}, "undo": [], "refuse": {"params": {"target_ref": "mix_none"}}},
  {"op": "mixer.set_input_bus_verified", "effect": "clear_only_region", "params": {"target_ref": "$strip0", "destination": {"kind": "bus", "number": 6}, "expected_current": {"kind": "bus", "number": 5}, "replace_existing": true}, "state": "bus_input", "clean": "input_setup", "read": "strip0.input", "expect": {"equals": {"kind": "bus", "number": 6}, "agrees": "after", "reply_says": {"state": "A", "before": {"kind": "bus", "number": 5}, "changed": true}}, "undo": [{"call": "mixer.set_input_bus_verified", "params": {"target_ref": "$strip0", "destination": {"kind": "bus", "number": 5}, "expected_current": {"kind": "bus", "number": 6}, "replace_existing": true}}], "refuse": {"params": {"target_ref": "$strip0", "destination": {"kind": "bus", "number": 6}, "expected_current": {"kind": "bus", "number": 9}, "replace_existing": true}, "error": "stale_snapshot"}},
  {"op": "tracks.sort_verified", "page": true, "params": {"criterion": "track_name", "expected_order": "$sorted_refs", "confirmed": true}, "state": "tracks", "clean": "tracks", "read": "tracks", "expect": {"equals": "$sorted_names", "differs": true, "delta": 0}, "gate": false, "undo": "edit", "refuse": {"params": {"criterion": "track_name", "expected_order": ["trk_none"], "confirmed": true}}, "moves": ["tracks_selected"]},
  {"op": "mixer.set_send_output_verified", "effect": "clear_only_region", "params": {"target_ref": "$strip0", "ordinal": 0, "destination": {"kind": "stereo_output"}, "expected_current": {"kind": "no_send"}, "replace_existing": false}, "read": "strip0.sends", "expect": {"appends": [[{"kind": "stereo_output"}, false]]}, "undo": [{"call": "mixer.set_send_output_verified", "params": {"target_ref": "$strip0", "ordinal": "$send0", "destination": {"kind": "no_send"}, "expected_current": {"kind": "stereo_output"}, "replace_existing": true}}], "refuse": {"params": {"target_ref": "$strip0", "ordinal": 9, "destination": {"kind": "stereo_output"}, "expected_current": {"kind": "no_send"}, "replace_existing": false}}},
  {"op": "mixer.get_send_destination_verified", "params": {"target_ref": "$strip0", "ordinal": "$send0"}, "state": "send", "read": "send0_route", "expect": {"agrees": "current_destination"}, "undo": [], "clean": "strip0.sends", "refuse": {"params": {"target_ref": "$strip0", "ordinal": 9}}},
  {"op": "mixer.get_send_bypass_verified", "params": {"target_ref": "$strip0", "ordinal": "$send0"}, "state": "send", "read": "send0_bypass", "expect": {"agrees": "bypassed"}, "undo": [], "clean": "strip0.sends", "refuse": {"params": {"target_ref": "$strip0", "ordinal": 9}}},
  {"op": "mixer.set_send_bypass_verified", "params": {"target_ref": "$strip0", "ordinal": "$send0", "bypassed": true, "expected_current": false}, "state": "send", "read": "send0_bypass", "expect": {"equals": true}, "undo": [{"call": "mixer.set_send_bypass_verified", "params": {"target_ref": "$strip0", "ordinal": "$send0", "bypassed": false, "expected_current": true}}], "clean": "strip0.sends", "refuse": {"params": {"target_ref": "$strip0", "ordinal": 9, "bypassed": true, "expected_current": false}}},
  {"op": "mixer.set_send_level_verified", "params": {"target_ref": "$strip0", "ordinal": "$send0", "level_db": "-6", "expected_current": "$send0_level"}, "state": "send", "read": "send0_level", "expect": {"equals": "-6"}, "undo": [{"call": "mixer.set_send_level_verified", "params": {"target_ref": "$strip0", "ordinal": "$send0", "level_db": "$initial_send_level", "expected_current": "-6"}}], "clean": "strip0.sends", "refuse": {"params": {"target_ref": "$strip0", "ordinal": "$send0", "level_db": "-6", "expected_current": "-12"}}},
  {"op": "mixer.set_send_mode_verified", "params": {"target_ref": "$strip0", "ordinal": "$send0", "mode": "$mode_after", "expected_current": "$mode_before"}, "state": "send", "read": "send0_mode", "expect": {"equals": "$checked_after"}, "undo": [{"call": "mixer.set_send_mode_verified", "params": {"target_ref": "$strip0", "ordinal": "$send0", "mode": "$mode_before", "expected_current": "$mode_after"}}], "clean": "strip0.sends", "refuse": {"params": {"target_ref": "$strip0", "ordinal": "$send0", "mode": "sideways", "expected_current": "$mode_before"}}},

  {"op": "mixer.ensure_aux_bus_verified", "state": "cross_track", "params": {"track": 0, "via": "send", "name": "Recipe return"}, "read": "aux_setup", "expect": {"aux_added": true}, "undo": [{"call": "mixer.remove_aux_bus_verified", "params": {"receipt": "$receipt", "confirmed": true}}], "refuse": {"params": {"track": 99}}},
  {"op": "mixer.set_volume", "case": "return", "gate": false, "params": {"target_ref": "$mix_target", "level_db": -6.0}, "read": "return_volume", "expect": {"equals": -6.0}, "undo": [{"call": "mixer.set_volume", "params": {"target_ref": "$mix_target", "level_db": "$mix_before"}}], "refuse": {"params": {"target_ref": "$mix_target", "level_db": 999}}, "state": "return_made", "clean": "aux_setup"},
  {"op": "mixer.set_pan", "case": "return", "gate": false, "params": {"target_ref": "$mix_target", "pan": -0.5}, "read": "return_pan", "expect": {"equals": -0.5}, "undo": [{"call": "mixer.set_pan", "params": {"target_ref": "$mix_target", "pan": "$mix_before"}}], "refuse": {"params": {"target_ref": "$mix_target", "pan": 999}}, "state": "return_made", "clean": "aux_setup"},
  {"op": "mixer.set_volume", "case": "stereo", "gate": false, "params": {"target_ref": "$mix_target", "level_db": -3.0}, "read": "stereo_volume", "expect": {"equals": [-3.0, "$master_before"]}, "undo": [{"call": "mixer.set_volume", "params": {"target_ref": "$mix_target", "level_db": "$mix_before"}}], "refuse": {"params": {"target_ref": "$mix_target", "level_db": 999}}},
  {"op": "mixer.remove_aux_bus_verified", "params": {"receipt": "$receipt", "confirmed": true}, "state": "return_made", "read": "aux_setup", "clean": "aux_setup", "expect": {"aux_added": false}, "undo": [], "refuse": {"params": {"receipt": "none", "confirmed": true}}},
  {"op": "mixer.get_side_chain_verified", "params": {"track": 0, "slot": 1, "plugin_name": "Compressor"}, "state": "compressor", "clean": "strip0.inserts", "read": "side_chain", "expect": {"agrees": "source", "is": {"kind": "none"}, "differs": false, "reply_says": {"state": "A", "write_attempted": false}}, "undo": [], "refuse": {"params": {"track": 0, "slot": 9, "plugin_name": "Compressor"}, "error": "target_plugin_mismatch"}},
  {"op": "mixer.set_side_chain_verified", "params": {"track": 0, "slot": 1, "plugin_name": "Compressor", "source": {"kind": "input", "ports": [1]}, "expected_current": {"kind": "none"}}, "state": "compressor", "clean": "strip0.inserts", "read": "side_chain", "expect": {"equals": {"kind": "input", "ports": [1]}, "agrees": "after", "reply_says": {"state": "A", "before": {"kind": "none"}, "changed": true}}, "undo": [{"call": "mixer.set_side_chain_verified", "params": {"track": 0, "slot": 1, "plugin_name": "Compressor", "source": {"kind": "none"}, "expected_current": {"kind": "input", "ports": [1]}}}], "refuse": {"params": {"track": 0, "slot": 1, "plugin_name": "Compressor", "source": {"kind": "input", "ports": [1]}, "expected_current": {"kind": "input", "ports": [2]}}, "error": "stale_snapshot"}},
  {"op": "mixer.insert_plugin", "params": {"track": 0, "plugin_name": "Compressor", "slot": 1, "confirmed": true}, "read": "strip0.inserts", "expect": {"adds": [["Compressor", false]]}, "undo": "edit", "refuse": {"params": {"track": 0, "plugin_name": "No Such Plug-in", "slot": 1, "confirmed": true}}},
  {"op": "mixer.remove_plugin", "params": {"track": 0, "slot": 1, "plugin_name": "Compressor", "confirmed": true}, "state": "compressor", "read": "strip0.inserts", "expect": {"removes": [["Compressor", false]]}, "undo": "edit", "clean": "strip0.inserts", "refuse": {"params": {"track": 0, "slot": 1, "plugin_name": "Limiter", "confirmed": true}}},
  {"op": "plugins.insert_verified", "params": {"track": 0, "insert": 1, "plugin": "Compressor", "expected_name": "$track0", "mode": "duplicate_applyback", "project_expected_path": "$copy"}, "read": "strip0.inserts", "expect": {"adds": [["Compressor", false]]}, "undo": "edit", "refuse": {"params": {"track": 0, "insert": 1, "plugin": "Compressor", "expected_name": "not its name", "mode": "duplicate_applyback", "project_expected_path": "$copy"}}, "effect": "insert_selects_audio_1"},
  {"op": "plugins.get_inventory", "params": {"track": 0}, "state": "compressor", "read": "strip0.insert_names", "expect": {"reply_has_all": true, "reply_says": {"complete": true}}, "undo": [], "clean": "strip0.inserts", "refuse": {"params": {"track": 99}, "report": {"track": 99, "success": true, "verified": false, "state": "B", "reason": "readback_unavailable", "binding_refusal_reason": "track_index_absent", "plugins_unknown_reason": "ax_subtree_unreadable"}}},
  {"op": "plugins.set_bypass_verified", "params": {"target_ref": "$strip0", "slot": 0, "bypassed": true}, "read": "strip0.inserts", "expect": {"adds": [["Channel EQ", true]]}, "undo": [{"call": "plugins.set_bypass_verified", "params": {"target_ref": "$strip0", "slot": 0, "bypassed": false}}], "refuse": {"params": {"target_ref": "$strip0", "slot": 9, "bypassed": true}}},
  {"op": "plugins.set_param_verified", "effect": "threshold_selects_audio_1", "params": {"track": 0, "insert": 1, "plugin": "Compressor", "param": "threshold", "value": 40, "unit": "normalized", "mode": "duplicate_applyback", "project_expected_path": "$copy"}, "state": "compressor", "read": "threshold", "expect": {"equals": 40, "reply_says": {"observed_normalized": 40, "verified": true}}, "undo": [{"call": "plugins.set_param_verified", "params": {"track": 0, "insert": 1, "plugin": "Compressor", "param": "threshold", "value": "$threshold_before", "unit": "normalized", "mode": "duplicate_applyback", "project_expected_path": "$copy"}}], "clean": "strip0.inserts", "refuse": {"params": {"track": 0, "insert": 1, "plugin": "Compressor", "param": "no such parameter", "value": 40, "unit": "normalized", "mode": "duplicate_applyback", "project_expected_path": "$copy"}}},
  {"op": "plugins.plan_parameter_changes", "params": {"target_ref": "$insert1", "changes": [{"param": "threshold", "value": 40, "unit": "normalized"}]}, "state": "compressor", "read": "threshold", "expect": {"threshold_plan": 40}, "undo": [], "clean": "strip0.inserts", "refuse": {"params": {"target_ref": "$insert1", "changes": [{"param": "threshold", "value": 101, "unit": "normalized"}]}, "error": "invalid_params"}},
  {"op": "plugins.get_param_verified", "params": {"target_ref": "$insert1", "param": "threshold"}, "state": "compressor", "read": "threshold", "expect": {"agrees": "observed_raw", "reply_says": {"raw_unit": "normalized", "write_attempted": false}}, "undo": [], "clean": "strip0.inserts", "refuse": {"params": {"target_ref": "$insert1", "param": "no such parameter"}}},

  {"op": "project.bounce", "case": "caf32f", "gate": false, "params": {"output_dir": "$bounces", "filename": "Recipe", "file_type": "caf", "bit_depth": "32f", "sample_rate": 48000}, "read": "bounced", "expect": {"adds": [["Recipe.caf", 48000, 2, true, "32f"]]}, "undo": [], "refuse": {"params": {"output_dir": "/no/such/folder", "filename": "Recipe", "file_type": "caf", "bit_depth": "32f", "sample_rate": 48000}}},
  {"op": "project.bounce", "case": "aiff24", "gate": false, "params": {"output_dir": "$bounces", "filename": "Recipe", "file_type": "aiff", "bit_depth": "24", "sample_rate": 48000}, "read": "bounced", "expect": {"adds": [["Recipe.aif", 48000, 2, true, "24"]]}, "undo": [], "refuse": {"params": {"output_dir": "/no/such/folder", "filename": "Recipe", "file_type": "aiff", "bit_depth": "24", "sample_rate": 48000}}},
  {"op": "project.bounce", "params": {"output_dir": "$bounces", "filename": "Recipe", "file_type": "wav", "bit_depth": "24", "sample_rate": 48000}, "read": "bounced", "expect": {"adds": [["Recipe.wav", 48000, 2, true]]}, "undo": [], "refuse": {"params": {"output_dir": "/no/such/folder", "filename": "Recipe", "file_type": "wav", "bit_depth": "24", "sample_rate": 48000}}},
  {"op": "project.export_run", "params": {"project": "$copy", "output_root": "$bounces", "range": "cycle", "confirmed": true}, "read": "bounced", "expect": {"adds": [["Recipes-bounce.wav", 48000, 2, true]], "reply_says": {"artifacts_verified": 1}}, "undo": [], "refuse": {"params": {"project": "$copy", "output_root": "$bounces", "range": "cycle"}}},
  {"op": "project.export_resume", "params": {"project": "$copy", "output_root": "$resume", "range": "cycle", "collision_policy": "skip_existing", "confirmed": true}, "read": "resume_files", "expect": {"differs": false, "reply_says": {"projects.0.artifacts.0.reason": "skipped_already_verified", "projects.0.artifacts.0.bounce_fired": false, "projects.0.artifacts.0.verified": true}}, "undo": [], "refuse": {"params": {"project": "$copy", "output_root": "$resume", "range": "cycle", "collision_policy": "skip_existing"}}, "state": "resume_seed"},

  {"op": "plugins.get_host_parameter_manifest", "params": {"target_ref": "$eq_ref", "expected_build_fingerprint": "$logic_build"}, "read": "host_rows", "expect": {"host_manifest": true, "reply_says": {"state": "A", "complete": true, "target_ref": "$eq_ref", "build_fingerprint": "$logic_build", "build_fingerprint_source": "caller_expected_unverified", "write_attempted": false}}, "undo": [], "refuse": {"params": {"target_ref": "$eq_ref", "plugin": "Compressor", "expected_build_fingerprint": "$logic_build"}, "error": "stale_target_reference"}},
  {"op": "plugins.get_channel_eq_state_verified", "params": {"target_ref": "$eq_ref"}, "read": "eq_controls", "expect": {"eq_controls": true, "reply_says": {"state": "A", "verified": true, "target_identity.plugin_id": "logic.stock.effect.channel_eq", "target_identity.insert": 0, "target_identity.track_index": 0, "complete": true}}, "undo": [], "refuse": {"params": {"target_ref": "ins_00000000-0000-0000-0000-000000000000"}, "error": "stale_target_reference"}},
  {"op": "plugins.set_eq_band_verified", "effect": "threshold_selects_audio_1", "params": {"track": 0, "insert": 0, "band": "Peak 1", "parameter": "Gain", "unit": "dB", "value": 3, "mode": "duplicate_applyback", "project_expected_path": "$copy"}, "read": "eq_gain", "expect": {"eq_gain": [0, 3], "eq_display": 3, "reply_says": {"state": "A", "verified": true, "target_identity.plugin_id": "logic.stock.effect.channel_eq", "target_identity.insert": 0, "target_identity.track_index": 0}}, "undo": [{"call": "plugins.set_eq_band_verified", "params": {"track": 0, "insert": 0, "band": "Peak 1", "parameter": "Gain", "unit": "dB", "value": 0, "mode": "duplicate_applyback", "project_expected_path": "$copy"}}], "refuse": {"params": {"track": 0, "insert": 0, "band": "Peak 1", "parameter": "Gain", "unit": "dB", "value": 3, "mode": "duplicate_applyback", "project_expected_path": "$second"}, "error": "project_identity_mismatch"}},
  {"op": "plugins.get_parameters_verified", "params": {"target_ref": "$eq_ref"}, "read": "eq_gain", "expect": {"eq_parameters": true, "reply_says": {"state": "A", "verified": true, "target_identity.plugin_id": "logic.stock.effect.channel_eq", "target_identity.insert": 0, "target_identity.track_index": 0, "complete": true, "write_attempted": false}}, "undo": [], "refuse": {"params": {"target_ref": "ins_00000000-0000-0000-0000-000000000000"}, "error": "stale_target_reference"}},
  {"op": "plugins.apply_parameters_verified", "effect": "threshold_selects_audio_1", "params": {"target_ref": "$eq_ref", "idempotency_key": "$eq_key", "confirmed": true, "changes": [{"param": "Peak1Gai", "value": -3}]}, "read": "eq_gain", "expect": {"eq_gain": [0, -3], "reply_says": {"state": "A", "verified": true, "target_identity.plugin_id": "logic.stock.effect.channel_eq", "target_identity.insert": 0, "target_identity.track_index": 0, "write_attempted": true}}, "undo": [{"call": "plugins.undo_parameters_verified", "params": {"target_ref": "$eq_ref", "idempotency_key": "$eq_key"}}], "refuse": {"params": {"target_ref": "$eq_ref", "idempotency_key": "recipe-invalid", "confirmed": true, "changes": [{"param": "master_gain", "value": 300, "unit": "dB"}]}, "error": "invalid_params"}},
  {"op": "plugins.undo_parameters_verified", "effect": "threshold_selects_audio_1", "params": {"target_ref": "$eq_ref", "idempotency_key": "$eq_key"}, "read": "eq_gain", "expect": {"eq_gain": [-3, 0], "reply_says": {"state": "A", "verified": true, "target_identity.plugin_id": "logic.stock.effect.channel_eq", "target_identity.insert": 0, "target_identity.track_index": 0, "write_attempted": true}}, "undo": [], "refuse": {"params": {"target_ref": "$eq_ref", "idempotency_key": "recipe-never-applied"}, "error": "invalid_params"}},
  {"op": "tracks.set_color_verified", "params": {"target_ref": "$color_ref", "expected_before": 9, "color": 81, "confirmed": true, "save": true}, "read": "saved_colors", "expect": {"equals": "$expected_rows", "inverse_params": "$saved_inverse", "reply_says": {"state": "A", "verified": true, "saved": true, "observed_color": 81}}, "undo": [{"call": "tracks.set_color_verified", "params": {"target_ref": "$color_ref", "expected_before": 81, "color": 9, "confirmed": true, "save": true}}], "refuse": {"params": {"target_ref": "$color_ref", "expected_before": 81, "color": 9, "confirmed": true, "save": true}, "error": "stale_snapshot", "reason": "expected_before_mismatch"}},
  {"op": "project.tempo_mode", "path": ["fileMenuBar", "projectSettingsMenuItem", "smartTempoSettingsMenuItem"], "params": {"mode": "$new_mode", "confirmed": true}, "read": "tempo_mode", "expect": {"equals": "$new_mode", "inverse_params": "$saved_inverse", "reply_says": {"state": "A", "observed": "$new_mode", "write_attempted": true}}, "undo": [{"call": "project.tempo_mode", "params": {"mode": "$old_mode", "confirmed": true}}], "refuse": {"params": {"mode": "adapt"}, "error": "invalid_params"}},
  {"op": "project.set_tempo_event", "params": {"path": "$copy", "generation": "$generation", "position": "$event_position", "events": "$initial_rows", "bpm": "$new_bpm", "confirmed": true}, "read": "tempo_events", "expect": {"equals": "$expected_rows", "inverse_params": "$saved_inverse", "reply_says": {"state": "A", "observed": "$new_bpm", "write_attempted": true}}, "undo": [{"call": "project.set_tempo_event", "params": {"path": "$copy", "generation": "$generation", "position": "$event_position", "events": "$expected_rows", "bpm": "$old_bpm", "confirmed": true}}], "refuse": {"params": {"path": "$copy", "generation": "expired", "position": "$event_position", "events": "$initial_rows", "bpm": "$new_bpm", "confirmed": true}, "error": "readback_unavailable", "reason": "stale_generation"}},
  {"op": "project.open", "params": {"path": "$second", "confirmed": true}, "read": "documents", "expect": {"adds": ["Second.logicx"]}, "undo": [{"call": "project.close", "params": {"path": "$second", "saving": "no", "confirmed": true}}], "refuse": {"params": {"path": "/no/such/project.logicx", "confirmed": true}}},
  {"op": "project.close", "params": {"path": "$second", "saving": "no", "confirmed": true}, "state": "second_open", "read": "documents", "expect": {"removes": ["Second.logicx"]}, "undo": [], "refuse": {"params": {"path": "/no/such/project.logicx", "saving": "no", "confirmed": true}}},

  {"op": "project.close", "case": "saving_yes", "gate": false, "params": {"confirmed": true, "path": "$second", "saving": "yes"}, "read": "reopened_mutes", "expect": {"is": [0]}, "undo": [], "refuse": {"params": {"confirmed": true, "path": "$second"}}, "apart": true},
  {"op": "project.close", "case": "saving_no", "gate": false, "params": {"confirmed": true, "path": "$second", "saving": "no"}, "read": "reopened_mutes", "expect": {"is": []}, "undo": [], "refuse": {"params": {"confirmed": true, "path": "$second"}}, "apart": true},
  {"op": "project.quit", "case": "saving_yes", "gate": false, "params": {"confirmed": true, "saving": "yes"}, "read": "reopened_mutes", "expect": {"is": [0]}, "undo": [], "refuse": {"params": {"confirmed": true}}, "apart": true},
  {"op": "project.quit", "case": "saving_no", "gate": false, "params": {"confirmed": true, "saving": "no"}, "read": "reopened_mutes", "expect": {"is": []}, "undo": [], "refuse": {"params": {"confirmed": true}}, "apart": true},
  {"op": "project.save_as", "params": {"path": "$saved", "confirmed": true}, "read": "saved_file", "expect": {"adds": ["Saved.logicx"]}, "undo": [], "refuse": {"params": {"path": "", "confirmed": true}}},
  {"op": "project.new", "apart": true, "state": "no_document", "read": "document_count", "expect": {"delta": 1}, "undo": [{"use": "no_document"}], "refuse": {"unknown": true}},
  {"op": "project.quit", "apart": true, "params": {"saving": "no", "confirmed": true}, "read": "logic_running", "expect": {"equals": false}, "undo": [{"call": "project.launch"}], "refuse": {"params": {"saving": "perhaps", "confirmed": true}}},
  {"op": "project.launch", "apart": true, "state": "logic_ended", "read": "logic_running", "expect": {"equals": true}, "undo": [], "inverse": false, "refuse": {"unknown": true}}
 ]
}
"""#
    // recipes:end
}
