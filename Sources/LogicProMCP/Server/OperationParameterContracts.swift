import Foundation
import MCP

/// #957 (ADR-003 remainder): what each command's parameters must be, and which are required, as the
/// dispatchers enforce them today.
///
/// The registry already names each command's parameters (`OperationSpec.allowedParams`), and the
/// opt-in rich schema projects those names (#1093). Value types and required keys were checked only
/// inside the dispatchers, through coercing helpers (`intParamOrNil` takes an integer, an integral
/// number or a string of digits; `stringParam` takes any scalar) and per-command refusals, and the
/// registry recorded none of it.
///
/// A rule here is a claim about the running dispatcher, not a second validator:
/// - `enforced(kind, sample)`: a value outside `kind` is refused before any channel runs. `sample`
///   is a value the dispatcher accepts for this parameter.
/// - `unconstrained(reason)`: the dispatcher coerces, defaults or ignores a value of another type,
///   so the schema states nothing about the parameter's type.
///
/// A required group is satisfied by any one of its keys. A dependent-required entry says that when
/// its key is present, every listed companion must also be present. When every unconditional group
/// and triggered dependency is satisfied with samples, the dispatcher routes the call. When one is
/// missing, it refuses before any channel runs. `Issue957ParameterContractCensusTests` drives every
/// dispatcher to check each of these claims, so a rule that states more than the runtime enforces
/// fails a test.
enum ParamKind: String, Sendable, Equatable {
    /// `intParamOrNil` / the MIDI dispatcher's `strictInt`: an integer, an integral number, or a
    /// string of digits.
    case integer
    /// `doubleParamOrNil`: a number or a numeric string.
    case number
    /// `stringParam`: a string, number or boolean, read as text.
    case scalar
    /// A raw `.stringValue` read: a string only.
    case string
    /// `strictBoolParam`: a JSON boolean only.
    case boolean
    /// `boolParamOrNil`: a boolean, "true"/"false"/"yes"/"no"/"1"/"0", or 0/1.
    case booleanLike
    /// A JSON object.
    case object
    /// A list given as a JSON array or as a comma-separated string.
    case listOrString
    /// A JSON array.
    case array
    /// A named value (string) or a number, as `step_input`'s duration takes either.
    case stringOrInteger

    /// The JSON schema for values of this kind. It admits every value the dispatcher accepts and
    /// may admit some it refuses (a string that is not a number, for `integer`), so the schema
    /// never refuses a request the server would take.
    var schema: Value {
        switch self {
        case .integer:
            return .object(["anyOf": .array([.object(["type": "integer"]), .object(["type": "string"])])])
        case .number:
            return .object(["anyOf": .array([.object(["type": "number"]), .object(["type": "string"])])])
        case .scalar:
            return .object(["type": .array(["string", "number", "boolean"])])
        case .string:
            return .object(["type": "string"])
        case .boolean:
            return .object(["type": "boolean"])
        case .booleanLike:
            return .object(["type": .array(["boolean", "string", "integer"])])
        case .object:
            return .object(["type": "object"])
        case .listOrString:
            return .object(["type": .array(["array", "string"])])
        case .array:
            return .object(["type": "array"])
        case .stringOrInteger:
            return .object(["type": .array(["string", "integer"])])
        }
    }

    /// A value of a JSON type this kind does not admit, which the census sends to show a refusal.
    var outsideValue: Value {
        switch self {
        case .object, .array, .listOrString, .boolean:
            return .int(7)
        default:
            return .object(["not": "this kind"])
        }
    }
}

struct ParamRule: Sendable, Equatable {
    let kind: ParamKind?
    let sample: Value?
    let reason: String?
    /// The only values the dispatcher takes, read from the dispatcher's own list, never typed here.
    let allowed: [String]?

    /// `allowed`, when given, must be the list the dispatcher checks the value against.
    static func enforced(_ kind: ParamKind, _ sample: Value, allowed: [String]? = nil) -> ParamRule {
        ParamRule(kind: kind, sample: sample, reason: nil, allowed: allowed)
    }

    /// `sample`, when given, is a value the dispatcher accepts, used to satisfy a required group.
    static func unconstrained(_ reason: String, sample: Value? = nil) -> ParamRule {
        ParamRule(kind: nil, sample: sample, reason: reason, allowed: nil)
    }

    /// The parameter's schema: its kind's, narrowed to `allowed` when there is a list, and empty
    /// when the rule is unconstrained.
    var schema: Value {
        guard let kind else { return .object([:]) }
        guard let allowed, var object = kind.schema.objectValue else { return kind.schema }
        object["enum"] = .array(allowed.map { .string($0) })
        return .object(object)
    }
}

struct OperationParameterContract: Sendable, Equatable {
    let params: [String: ParamRule]
    /// Each group is satisfied by any one of its alternatives. An alternative is one key, or keys
    /// joined by `+` that must all be present (`category+preset`).
    let required: [[String]]
    /// Optional parameters that acquire companions when present. Symmetric entries express an
    /// all-or-none group without making that group unconditionally required.
    let dependentRequired: [String: [String]]

    init(
        params: [String: ParamRule],
        required: [[String]],
        dependentRequired: [String: [String]] = [:]
    ) {
        self.params = params
        self.required = required
        self.dependentRequired = dependentRequired
    }

    /// The keys of one alternative.
    static func keys(of alternative: String) -> [String] {
        alternative.split(separator: "+").map(String.init)
    }
}

extension OperationRegistry {
    // MARK: - Shared rules

    private static let targetRef = ParamRule.unconstrained(
        "a stable target reference is resolved against the target registry; a stale or ill-formed one answers stale_target_reference")
    private static let projectRef = ParamRule.unconstrained(
        "the project reference is compared with the open project; a mismatch answers its own refusal")
    private static func index(_ sample: Int = 0) -> ParamRule { .enforced(.integer, .int(sample)) }
    private static let port = ParamRule.enforced(.string, .string("midi"), allowed: MIDIDispatcher.validPorts.sorted())
    private static let channel = ParamRule.enforced(.integer, .int(1))
    private static let indexGroup = ["index", "track", "target_ref"]
    /// Corroborates an index-bound write. With a target_ref it is not read at all, and without one a
    /// value that is not a string reads as absent and the write is refused for want of it (#1104
    /// review R1: declared a string, it refused requests the runtime takes).
    private static let expectedName = ParamRule.unconstrained(
        "compared with the track at the index; not read when a target_ref is given", sample: .string("Track 1"))
    /// The planner parses its own input; these samples pass that parse and are then refused only
    /// because no plan or inspection with these ids is retained.
    private static let planSessionRepairSamples: [String: Value] = [
        "plan_id": .string("plan-957"), "snapshot_id": .string("snapshot-957"), "policy": .object([:]),
    ]
    /// The plugin write fields. The dispatcher omits one that does not read; the Accessibility channel
    /// then refuses before reading anything: a missing selector or value at its step 1 (invalid_params),
    /// a mode other than duplicate_applyback (unsupported_mode), a missing project path
    /// (project_path_required). A plugin-insert target_ref supplies the track and the insert.
    private static func pluginWriteRules(_ keys: [String], reasons: [String: String] = [:]) -> [String: ParamRule] {
        Dictionary(uniqueKeysWithValues: keys.map { key in
            (key, ParamRule.unconstrained(reasons[key] ?? pluginWriteReasons[key]
                                            ?? "omitted when it does not read; the channel's step 1 then refuses a missing one",
                                          sample: pluginWriteSamples[key]))
        })
    }
    private static let pluginWriteReasons: [String: String] = [
        "mode": "only duplicate_applyback is taken; any other value, or none, is refused as unsupported_mode before anything is read",
        "project_expected_path": "required: refused as project_path_required when absent, then compared with Logic's front document",
        "unit": "optional; when absent the unit comes from the parameter's metadata",
    ]
    /// A named Channel EQ write refuses a missing unit (invalid_params), after the front-document
    /// comparison, so the census does not reach it; declared from the channel's own check.
    private static let channelEQReasons: [String: String] = [
        "unit": "required for a named Channel EQ parameter: refused as invalid_params when absent",
    ]
    /// Values that pass the channel's checks up to the front-document comparison.
    private static let pluginWriteSamples: [String: Value] = [
        "track": .int(0), "insert": .int(0), "slot": .int(0), "plugin": .string("Gain"), "plugin_id": .string("Gain"),
        "plugin_name": .string("Gain"), "param": .string("Gain"), "band": .string("Low Cut"),
        "parameter": .string("Frequency"), "value": .int(0), "unit": .string("Hz"), "mode": .string("duplicate_applyback"),
        "project_expected_path": .string("/tmp/lpm-957.logicx"),
    ]
    /// Export inputs: placeholders the census replaces with a project package and an output folder it makes.
    private static let exportSamples: [String: Value] = [
        "path": .string("/tmp/lpm-957.logicx"), "project": .string("/tmp/lpm-957.logicx"),
        "projects": .array([.string("/tmp/lpm-957.logicx")]),
        "output_root": .string("/tmp/lpm-957-out"), "outputRoot": .string("/tmp/lpm-957-out"),
    ]

    /// Commands with parameters. A command with none has no entry.
    static let parameterContracts: [OperationID: OperationParameterContract] = {
        var contracts: [String: OperationParameterContract] = [
            // logic_transport
            "transport.set_tempo": .init(params: ["bpm": .enforced(.number, .int(120)), "tempo": .enforced(.number, .int(120))],
                                         required: [["bpm", "tempo"]]),
            "transport.goto_position": .init(params: [
                "bar": index(9),
                "position": .unconstrained("read as text with 1.1.1.1 as the default, so an object or array goes to bar 1",
                                           sample: .string("9.1.1.1")),
            ], required: [["bar", "position"]]),
            "transport.set_cycle_range": .init(params: ["start": index(1), "end": index(4)], required: [["start"], ["end"]]),

            // logic_mixer
            "mixer.set_volume": .init(params: [
                "index": index(), "track": index(), "target_ref": targetRef, "project_ref": projectRef,
                "level_db": .enforced(.scalar, .string("-6.0")),
            ], required: [indexGroup, ["level_db"]]),
            "mixer.set_pan": .init(params: [
                "index": index(), "track": index(), "target_ref": targetRef, "project_ref": projectRef,
                "value": .enforced(.number, .int(0)), "pan": .enforced(.number, .int(0)),
            ], required: [indexGroup, ["value", "pan"]]),
            "mixer.set_master_volume": .init(params: ["level_db": .enforced(.scalar, .string("-6.0"))], required: [["level_db"]]),
            "mixer.bank": .init(params: ["direction": .enforced(.scalar, .string("right"), allowed: MixerDispatcher.bankDirections),
                                         "count": index(1)],
                                required: [["direction"]]),
            "mixer.remove_plugin": .init(params: [
                "track": index(), "slot": index(), "target_ref": targetRef, "project_ref": projectRef,
                "plugin_name": .enforced(.string, .string("Gain")),
                "confirmed": .enforced(.boolean, .bool(false)),
            ], required: [["track", "target_ref"], ["slot"], ["plugin_name"]]),
            "mixer.insert_plugin": .init(params: [
                "expected_input_bus": index(1),
                "track": index(), "track_index": index(), "index": index(),
                "target_ref": targetRef, "project_ref": projectRef,
                "slot": index(), "insert": index(),
                "plugin_name": .unconstrained("read as text; one alias that does not read as text is skipped for the next",
                                              sample: .string("Gain")),
                "plugin": .unconstrained("read as text; one alias that does not read as text is skipped for the next",
                                         sample: .string("Gain")),
                "name": .unconstrained("read as text; one alias that does not read as text is skipped for the next",
                                       sample: .string("Gain")),
                "confirmed": .enforced(.boolean, .bool(false)),
                "configuration": .unconstrained("read as text and checked by the channel against the strip's menu"),
                "channel_configuration": .unconstrained("read as text and checked by the channel against the strip's menu"),
            ], required: [["track", "track_index", "index", "target_ref"], ["plugin_name", "plugin", "name"]]),
            "mixer.set_output_verified": .init(params: [
                "inverse_id": .enforced(.string, .string("receipt")),
                "index": index(), "track": index(), "target_ref": targetRef, "project_ref": projectRef,
                "destination": .enforced(.object, .object(["kind": "bus", "number": .int(1)])),
                "expected_current": .enforced(.object, .object(["kind": "bus", "number": .int(2)])),
            ], required: [indexGroup, ["destination"]]),
            "mixer.get_output_verified": .init(params: [
                "target_ref": .enforced(.string, .string("mix_lpm_contract_291")), "project_ref": projectRef,
            ], required: [["target_ref"]]),
            "mixer.get_input_bus_verified": .init(params: [
                "target_ref": .enforced(.string, .string("mix_lpm_contract_291")), "project_ref": projectRef,
            ], required: [["target_ref"]]),
            "mixer.set_input_bus_verified": .init(params: [
                "inverse_id": .enforced(.string, .string("receipt")),
                "target_ref": .enforced(.string, .string("mix_lpm_contract_291")), "project_ref": projectRef,
                "destination": .enforced(.object, .object(["kind": "bus", "number": .int(1)])),
                "expected_current": .enforced(.object, .object(["kind": "bus", "number": .int(256)])),
                "replace_existing": .enforced(.boolean, .bool(true)),
            ], required: [["target_ref"], ["destination"], ["expected_current"], ["replace_existing"]]),
            "mixer.get_send_destination_verified": .init(params: [
                "target_ref": .enforced(.string, .string("mix_lpm_contract_291")), "project_ref": projectRef,
                "ordinal": index(1),
            ], required: [["target_ref"],["ordinal"]]),
            "mixer.get_send_bypass_verified": .init(params: [
                "target_ref": .enforced(.string, .string("mix_lpm_contract_291")), "project_ref": projectRef,
                "ordinal": index(1),
            ], required: [["target_ref"], ["ordinal"]]),
            "mixer.set_send_bypass_verified": .init(params: [
                "target_ref": .enforced(.string, .string("mix_lpm_contract_291")), "project_ref": projectRef,
                "ordinal": index(1), "bypassed": .enforced(.boolean, .bool(true)),
                "expected_current": .enforced(.boolean, .bool(false)),
            ], required: [["target_ref"], ["ordinal"], ["bypassed"], ["expected_current"]]),
            "mixer.set_send_level_verified": .init(params: [
                "target_ref": .enforced(.string, .string("mix_lpm_contract_291")), "project_ref": projectRef,
                "ordinal": index(1), "level_db": .enforced(.string, .string("-6")),
                "expected_current": .enforced(.string, .string("-∞")),
            ], required: [["target_ref"], ["ordinal"], ["level_db"], ["expected_current"]]),
            "mixer.set_send_mode_verified": .init(params: [
                "target_ref": .enforced(.string, .string("mix_lpm_contract_291")), "project_ref": projectRef,
                "ordinal": index(1), "mode": .enforced(.string, .string("pre_fader")),
                "expected_current": .enforced(.string, .string("post_fader")),
            ], required: [["target_ref"], ["ordinal"], ["mode"], ["expected_current"]]),
            "mixer.set_send_output_verified": .init(params: [
                "inverse_id": .enforced(.string, .string("receipt")),
                "target_ref": .enforced(.string, .string("mix_lpm_contract_291")), "project_ref": projectRef,
                "ordinal": .enforced(.integer, .int(1)),
                "destination": .enforced(.object, .object(["kind": "physical", "ports": .array([.int(3), .int(4)])])),
                "expected_current": .enforced(.object, .object(["kind": "stereo_output"])),
                "replace_existing": .enforced(.boolean, .bool(true)),
                "allow_create_aux": .enforced(.boolean, .bool(false)),
            ], required: [["target_ref"], ["ordinal"], ["destination"], ["expected_current"], ["replace_existing"]]),

            "mixer.ensure_aux_bus_verified": .init(params: [
                "confirmed": .enforced(.boolean, .bool(true)), "allow_create_aux": .enforced(.boolean, .bool(false)),
                "idempotency_key": .enforced(.string, .string("auxbus_preview")),
                "confirmed_plan_hash": .enforced(.string, .string(String(repeating: "a", count: 64))),
                "track": index(), "target_ref": targetRef, "project_ref": projectRef,
                "via": .enforced(.string, .string("send"), allowed: ["send", "output"]),
                "bus": index(1), "name": .enforced(.string, .string("Reverb")),
                "level_db": .enforced(.scalar, .string("-6.0")),
                "output": .enforced(.object, .object(["kind": "stereo_output"])),
            ], required: [["track", "target_ref"]], dependentRequired: [
                "confirmed": ["confirmed_plan_hash", "idempotency_key"],
                "confirmed_plan_hash": ["confirmed", "idempotency_key"],
                "idempotency_key": ["confirmed", "confirmed_plan_hash"],
            ]),
            "mixer.remove_aux_bus_verified": .init(params: [
                "receipt": .enforced(.string, .string("auxbus_lpm_contract_967")), "confirmed": .enforced(.boolean, .bool(true)),
            ], required: [["receipt"]]),
            "mixer.get_side_chain_verified": .init(params: [
                "track": index(), "target_ref": targetRef, "project_ref": projectRef,
                "slot": index(), "plugin_name": .enforced(.string, .string("Compressor")),
            ], required: [["track", "target_ref"], ["slot"], ["plugin_name"]]),
            "mixer.set_side_chain_verified": .init(params: [
                "inverse_id": .enforced(.string, .string("receipt")),
                "track": index(), "target_ref": targetRef, "project_ref": projectRef,
                "slot": index(), "plugin_name": .enforced(.string, .string("Compressor")),
                "source": .enforced(.object, .object(["kind": "bus", "number": .int(1)])),
                "expected_current": .enforced(.object, .object(["kind": "none"])),
            ], required: [["track", "target_ref"], ["slot"], ["plugin_name"], ["source"]]),

            // logic_navigate
            "navigate.goto_bar": .init(params: ["bar": index(9)], required: [["bar"]]),
            "navigate.goto_marker": .init(params: [
                "index": index(),
                "name": .unconstrained("read as text, and not read at all when an index is given", sample: .string("Verse")),
            ], required: [["index", "name"]]),
            "navigate.create_marker": .init(params: [
                "name": .unconstrained("read as text; a value that does not read as text leaves the marker to be named by Logic"),
            ], required: []),
            "navigate.delete_marker": .init(params: ["index": index()], required: [["index"]]),
            "navigate.rename_marker": .init(params: ["index": index(), "name": .enforced(.scalar, .string("Verse"))],
                                       required: [["index"], ["name"]]),
            "navigate.set_zoom": .init(params: [
                "axis": .enforced(.string, .string("horizontal"), allowed: ["horizontal", "vertical"]),
                "level": .unconstrained("read as text with fit as the default; vertical fit is refused", sample: .string("8")),
                "direction": .unconstrained("read as text with fit as the default; vertical fit is refused", sample: .string("8")),
            ], required: [["level", "direction"]]),
            "navigate.toggle_view": .init(params: [
                "view": .unconstrained("read as text with mixer as the default", sample: .string("mixer")),
                "visible": .enforced(.boolean, .bool(true)),
            ],
                                     required: [["view"]]),

            // logic_edit
            // #1692: which regions Edit > Repeat > Once duplicates. Defaults to the selection, as before.
            "edit.duplicate": .init(params: [
                "scope": .enforced(.string, .string("selection"), allowed: AccessibilityChannel.DuplicateScope.allCases.map(\.rawValue)),
            ], required: []),
            "edit.region_tempo": .init(params: [
                "delete_flex_markers": .enforced(.boolean, .bool(false)),
                "flex": .enforced(.boolean, .bool(true)),
                "smart_tempo": .enforced(.string, .string("On")),
                "confirmed": .enforced(.boolean, .bool(true)),
            ], required: [], dependentRequired: ["delete_flex_markers": ["smart_tempo", "confirmed"],
                                                 "flex": ["confirmed"], "smart_tempo": ["confirmed"]]),
            "edit.quantize": .init(params: [
                "value": .enforced(.string, .string("1/16"), allowed: EditDispatcher.validQuantizeGrids),
                "grid": .enforced(.string, .string("1/16"), allowed: EditDispatcher.validQuantizeGrids),
            ], required: [["value", "grid"]]),
            "edit.rename_region": .init(params: [
                "track": .enforced(.integer, .int(0)), "start_bar": .enforced(.integer, .int(1)),
                "current_name": .enforced(.string, .string("MIDI Region")),
                "name": .enforced(.string, .string("Verse")),
                "replace_existing": .enforced(.boolean, .bool(true)),
            ], required: [["track"], ["start_bar"], ["current_name"], ["name"]]),
            "edit.create_region": .init(params: [
                "track": .enforced(.integer, .int(0)), "track_name": .enforced(.string, .string("Lyrics")),
                "start_bar": .enforced(.integer, .int(5)), "name": .enforced(.string, .string("First line")),
            ], required: [["track"], ["track_name"], ["start_bar"]]),
            "edit.write_chord": .init(params: [
                "bar": .enforced(.integer, .int(5)), "beat": .enforced(.integer, .int(3)),
                "root": .enforced(.string, .string("D")),
                "quality": .enforced(.string, .string("major"), allowed: EditDispatcher.chordQualities),
                "extensions": .enforced(.array, .array([.string("7")])),
                "bass": .enforced(.string, .string("F#")),
                "replace_existing": .enforced(.boolean, .bool(false)),
            ], required: [["bar"], ["root"], ["quality"]]),

            // logic_midi
            "midi.send_note": .init(params: [
                "note": index(60), "velocity": index(100), "duration_ms": index(200), "channel": channel, "port": port,
            ], required: [["note"]]),
            "midi.send_chord": .init(params: [
                "notes": .enforced(.listOrString, .array([.int(60), .int(64)])), "velocity": index(100),
                "duration_ms": index(200), "channel": channel, "port": port,
            ], required: [["notes"]]),
            "midi.send_cc": .init(params: ["controller": index(7), "value": index(100), "channel": channel, "port": port],
                                  required: [["controller"], ["value"]]),
            "midi.send_program_change": .init(params: ["program": index(1), "channel": channel, "port": port],
                                              required: [["program"]]),
            // #1692: `value` is unsigned (centre 8192), `signed_value` signed (centre 0); exactly one.
            "midi.send_pitch_bend": .init(params: [
                "value": index(8192),
                "signed_value": .unconstrained(
                    "an integer -8192..8191 the dispatcher checks itself; refused beside value, so the census cannot send it with the others",
                    sample: .int(0)),
                "channel": channel, "port": port,
            ], required: [["value", "signed_value"]]),
            "midi.send_aftertouch": .init(params: ["value": index(64), "channel": channel, "port": port],
                                          required: [["value"]]),
            "midi.send_sysex": .init(params: [
                "bytes": .unconstrained("an array of bytes or hex text; a value of another type is skipped for data",
                                        sample: .array([.int(0xF0), .int(0x7E), .int(0xF7)])),
                "data": .unconstrained("hex text only, and not read when bytes is given", sample: .string("F0 7E F7")),
            ], required: [["bytes", "data"]]),
            "midi.play_sequence": .init(params: ["notes": .enforced(.string, .string("60,0,200")), "port": port],
                                        required: [["notes"]]),
            "midi.step_input": .init(params: ["note": index(60), "duration": .enforced(.stringOrInteger, .string("1/8"))],
                                     required: [["note"], ["duration"]]),
            "midi.mmc_locate": .init(params: [
                "bar": index(9),
                "time": .unconstrained("not read when a bar is given; alone, a value that is not HH:MM:SS:FF text is refused",
                                       sample: .string("00:00:01:00")),
            ],
                                     required: [["bar", "time"]]),
            "midi.import_file": .init(params: ["path": .enforced(.string, .string("/tmp/lpm-957.mid"))], required: [["path"]]),
            "midi.export_track_midi": .init(params: [
                "project_ref": .enforced(.string, .string("prj_00000000-0000-0000-0000-000000000001")),
                "target_ref": .enforced(.string, .string("trk_00000000-0000-0000-0000-000000000002")),
                "path": .enforced(.string, .string("/tmp/lpm-track.mid")),
                "allow_temporary_track_rename": .enforced(.boolean, .bool(false)),
            ], required: [["project_ref"], ["target_ref"], ["path"]]),
            "midi.transform_region": .init(params: [
                "action": .enforced(.string, .string("preview")),
                "region_ref": .enforced(.string, .string("rgn_00000000-0000-0000-0000-000000000001")),
                "plan_ref": .enforced(.string, .string("plan_00000000-0000-0000-0000-000000000001")),
                "velocity": .enforced(.integer, .int(91)),
                "semitones": .enforced(.integer, .int(2)),
                "scale_percent": .enforced(.integer, .int(120)),
                "pivot": .enforced(.integer, .int(64)),
                "save_project": .enforced(.boolean, .bool(true)),
            ], required: [["action"], ["region_ref", "plan_ref"]]),
            "midi.read_region_events": .init(params: [
                "region_ref": .enforced(.string, .string("rgn_00000000-0000-0000-0000-000000000001")),
                "sequence_ref": .enforced(.string, .string("seq_00000000-0000-0000-0000-000000000002")),
            ], required: [["region_ref"]]),
            "midi.read_track_notes": .init(params: [
                "project_ref": .enforced(.string, .string("prj_00000000-0000-0000-0000-000000000001")),
                "target_ref": .enforced(.string, .string("trk_00000000-0000-0000-0000-000000000002")),
                "allow_temporary_track_rename": .enforced(.boolean, .bool(false)),
            ], required: [["project_ref"], ["target_ref"]]),
            "midi.create_virtual_port": .init(params: ["name": .unconstrained("read as text with Virtual Port as the default")],
                                              required: []),

            // logic_tracks
            "tracks.set_color_verified": .init(params: [
                "target_ref": .enforced(.string, .string("trk_00000000-0000-0000-0000-000000000002")),
                "colors": .enforced(.array, .array([.object(["target_ref": .string("trk_1"), "color": .int(73), "expected_before": .int(81)])])),
                "project_ref": projectRef, "color": index(73), "expected_before": index(81),
                "confirmed": .enforced(.boolean, .bool(true)), "save": .enforced(.boolean, .bool(true)),
            ], required: [["target_ref+color+expected_before", "colors"], ["confirmed"], ["save"]]),
            "tracks.select": .init(params: [
                "index": index(), "track": index(), "target_ref": targetRef, "project_ref": projectRef,
                "name": .unconstrained("read as text, and not read at all when an index is given", sample: .string("Track 1")),
            ], required: [["index", "track", "name", "target_ref"]]),
            "tracks.delete": .init(params: [
                "index": index(), "track": index(), "target_ref": targetRef, "project_ref": projectRef,
                "expected_name": expectedName,
            ], required: [indexGroup, ["expected_name", "target_ref"]]),
            "tracks.duplicate": .init(params: [
                "index": index(), "track": index(), "target_ref": targetRef, "project_ref": projectRef,
                "expected_name": expectedName,
            ], required: [indexGroup, ["expected_name", "target_ref"]]),
            "tracks.rename": .init(params: [
                "index": index(), "track": index(), "target_ref": targetRef, "project_ref": projectRef,
                "name": .enforced(.scalar, .string("Lead")),
            ], required: [indexGroup, ["name"]]),
            "tracks.set_input_monitoring": .init(params: [
                "index": index(), "track": index(), "target_ref": targetRef, "project_ref": projectRef,
                "expected_name": expectedName,
                "enabled": .enforced(.booleanLike, .bool(true)),
            ], required: [indexGroup, ["enabled"], ["expected_name", "target_ref"]]),
            "tracks.set_automation": .init(params: [
                "index": index(), "track": index(), "target_ref": targetRef, "project_ref": projectRef,
                "mode": .enforced(.scalar, .string("read"), allowed: TrackDispatcher.automationModes),
            ], required: [indexGroup, ["mode"]]),
            "tracks.set_instrument": .init(params: [
                "index": index(), "target_ref": targetRef, "project_ref": projectRef,
                "expected_name": expectedName,
                "path": .unconstrained("read as text, and not needed when category and preset are given",
                                       sample: .string("Bass/Electric Bass")),
                "category": .unconstrained("read as text, and not needed when a path is given", sample: .string("Bass")),
                "preset": .unconstrained("read as text, and not needed when a path is given", sample: .string("Electric Bass")),
            ], required: [["index", "target_ref"], ["path", "category+preset"], ["expected_name", "target_ref"]]),
            "tracks.resolve_path": .init(params: ["path": .enforced(.scalar, .string("Bass/Electric Bass"))], required: [["path"]]),
            "tracks.scan_library": .init(params: ["mode": .unconstrained("read as text; empty or disk, anything else is refused")],
                                        required: []),
            "tracks.scan_plugin_presets": .init(params: [
                "submenuOpenDelayMs": index(250),
                "mode": .unconstrained("ax (default, the focused plug-in window) or disk (.pst files, no window)", sample: .string("disk")),
                "plugin": .unconstrained("mode disk: the plug-in's settings folder name on disk", sample: .string("Channel EQ")),
            ], required: []),
            "tracks.list_library": .init(params: [
                "mode": .unconstrained("ax (default, the Library panel) or disk (the factory Library on disk)", sample: .string("disk")),
            ], required: []),
            "tracks.record_sequence": .init(params: [
                "bar": index(9), "notes": .enforced(.string, .string("60:0:480")), "tempo": .enforced(.number, .int(120)),
                "instrument": .unconstrained("read and reported back as ignored; it never selects an instrument"),
                "instrument_path": .unconstrained("read and reported back as ignored; it never selects an instrument"),
                "target_track": index(0),
                "target_expected_name": .enforced(.string, .string("Track 1")),
            ], required: [["notes"]], dependentRequired: [
                "target_track": ["target_expected_name"],
                "target_expected_name": ["target_track"],
            ]),
            "tracks.sort_verified": .init(params: [
                "criterion": .enforced(.scalar, .string("midi_channel"), allowed: TrackSortCriterion.allCases.map(\.rawValue)),
                "expected_order": .enforced(.array, .array([.string("trk:1")])),
                "confirmed": .unconstrained("read only after expected_order resolves to live tracks"),
            ], required: [["criterion"], ["expected_order"]]),
            "tracks.stack": .init(params: [
                "action": .enforced(.string, .string("read"), allowed: ["read", "create", "flatten", "move", "add", "remove"]),
                "name": .enforced(.string, .string("Vocals")),
                "after_index": index(0), "confirmed": .enforced(.boolean, .bool(true)),
                "kind": .enforced(.string, .string("folder"), allowed: ["folder", "summing"]),
                "indices": .enforced(.array, .array([.int(0), .int(1)])),
                "stack_index": index(0), "save": .enforced(.boolean, .bool(true)),
            ], required: [["action"]]),

            // logic_system
            "system.help": .init(params: [
                "category": .unconstrained("a value that is not a string skips the unknown-category refusal and returns the full help"),
            ], required: []),
            "system.list_recent_traces": .init(params: ["limit": index(5)], required: []),
            "system.get_trace": .init(params: ["trace_id": .enforced(.string, .string("lpmcp_00000000-0000-0000-0000-000000000957"))],
                                      required: [["trace_id"]]),
            "system.clear_traces": .init(params: ["confirmed": .enforced(.boolean, .bool(true))], required: [["confirmed"]]),
            "system.dialog_respond": .init(params: [
                "dialog_ref": .enforced(.string, .string("dlg_00000000-0000-0000-0000-000000001696")),
                "button": .enforced(.string, .string("cancel")),
                "label": .enforced(.string, .string("cancel")),
                "confirm": .enforced(.boolean, .bool(false)),
            ], required: [["dialog_ref"], ["button", "label"]]),
            "system.permissions": .init(params: ["request": .enforced(.boolean, .bool(false))], required: []),
            "system.doctor": .init(params: ["report": .enforced(.boolean, .bool(false))], required: []),
            "system.export_support_bundle": .init(params: ["dir": .enforced(.string, .string("lpm-957-bundle"))], required: []),
            "system.setup_arm_key": .init(params: [
                "consent": .unconstrained("only the string \"true\" consents; any other value, a JSON true included, reads as no consent"),
            ], required: []),
            "system.setup_midi_key_commands": .init(params: [
                "consent": .enforced(.string, .string("true"), allowed: ["true"]),
                "mode": .enforced(.string, .string("check"), allowed: ["check", "apply"]),
            ], required: [["consent"], ["mode"]]),
            "system.setup_control_surface": .init(params: [
                "consent": .unconstrained("only the string \"true\" consents; any other value, a JSON true included, reads as no consent"),
                "surface": .unconstrained("\"osc\" sets up the #1906 OSC surface instead of Mackie Control, \"osc_off\" turns it off; read after consent"),
            ], required: []),

            // logic_audio: analysis runs in the server, so a refusal is the reply, not a channel left idle.
            "audio.analyze_file": .init(params: Dictionary(uniqueKeysWithValues: [
                "expected_channel_count", "expected_duration_seconds", "expected_sample_rate", "max_decoded_frames",
                "max_duration_drift_seconds", "max_input_duration_seconds", "max_input_file_size_bytes", "max_peak_dbfs",
                "max_silence_ratio", "maximum_decoded_frames", "maximum_duration_drift_seconds",
                "maximum_input_duration_seconds", "maximum_input_file_size_bytes", "maximum_peak_dbfs",
                "maximum_silence_ratio", "min_duration_seconds", "min_file_size_bytes", "minimum_duration_seconds",
                "minimum_file_size_bytes", "near_silence_dbfs", "near_silence_threshold_dbfs",
            ].map { ($0, ParamRule.unconstrained("a value that does not read as a number leaves the policy's default")) })
                .merging([
                    "output_root": .unconstrained("a value that is not a string is kept as a path no confinement accepts, refused later as unsafe_path"),
                    "path": .unconstrained("read as text; a missing or unreadable path is analyzed and reported as not existing, not refused"),
                ]) { _, new in new },
                required: []),
            "audio.analyze_spectrum": .init(params: [
                "path": .unconstrained("read as text; the analyzer refuses a path it cannot open",
                                    sample: .string("/tmp/lpm-957-no-such-file.wav")),
                "target_curve": .enforced(.array, .array([
                    .object(["center_hz": .double(20), "energy_dbfs": .double(-40)]),
                    .object(["center_hz": .double(20_000), "energy_dbfs": .double(-10)]),
                ])),
            ],
                                            required: [["path"]]),
            "audio.compare_spectra": .init(params: [
                "comparison_mode": .enforced(.string, .string("absolute"),
                                    allowed: SpectralComparisonResult.Mode.allCases.map(\.rawValue)),
                "before_path": .unconstrained("read as text; the analyzer refuses a path it cannot open",
                                    sample: .string("/tmp/lpm-957-no-such-file.wav")),
                "after_path": .unconstrained("read as text; the analyzer refuses a path it cannot open",
                                    sample: .string("/tmp/lpm-957-no-such-file.wav")),
                "output_root": .unconstrained("a value that is not a string is kept as a path no confinement accepts, refused later as unsafe_path"),
            ], required: [["before_path"], ["after_path"]]),
            "audio.recommend_eq": .init(params: [
                "path": .unconstrained("read as text; the analyzer refuses a path it cannot open",
                                    sample: .string("/tmp/lpm-957-no-such-file.wav")),
                "minimum_level": .enforced(.number, .double(0.6)),
            ], required: [["path"]]),
            "audio.recommend_compressor": .init(params: [
                "path": .unconstrained("read as text; the analyzer refuses a path it cannot open",
                                    sample: .string("/tmp/lpm-957-no-such-file.wav")),
            ], required: [["path"]]),

            // logic_plugins: the dispatcher omits a value that does not read, and the channel's own
            // schema step refuses the request, so those refusals come after a channel ran.
            "plugins.get_inventory": .init(params: Dictionary(uniqueKeysWithValues: ["index", "track", "track_index"].map {
                ($0, ParamRule.unconstrained("omitted when it does not read as an integer; the channel then refuses the request",
                                             sample: .int(0)))
            }).merging(["reveal_mixer": .enforced(.boolean, .bool(false)), "target_ref": targetRef,
                        "project_ref": projectRef],uniquingKeysWith:{ _,new in new }),
                required: [["index", "track", "track_index", "target_ref"]]),
            "plugins.get_host_parameter_manifest": .init(params: [
                "target_ref": .enforced(.string, .string("ins_lpm_contract_306")),
                "project_ref": projectRef,
                "expected_build_fingerprint": .enforced(.string, .string("vendor-build-1")),
                "plugin": .enforced(.string, .string("Compressor")),
                "plugin_id": .enforced(.string, .string("logic.stock.effect.compressor")),
                "plugin_name": .enforced(.string, .string("Compressor")),
                "track": .enforced(.integer, .int(0)),
                "insert": .enforced(.integer, .int(6)),
            ], required: [["target_ref"], ["expected_build_fingerprint"]]),
            "plugins.get_param_verified": .init(params: [
                "target_ref": .enforced(.string, .string("ins_lpm_contract_955")), "project_ref": projectRef,
                "param": .enforced(.string, .string("threshold")),
                "unit": .enforced(.string, .string("normalized")),
                "plugin": .enforced(.string, .string("Compressor")),
                "plugin_id": .enforced(.string, .string("logic.stock.effect.compressor")),
                "plugin_name": .enforced(.string, .string("Compressor")),
                "track": .enforced(.integer, .int(0)),
                "insert": .enforced(.integer, .int(6)),
            ], required: [["target_ref"], ["param"]]),
            "plugins.get_channel_eq_state_verified": .init(params: [
                "target_ref": .enforced(.string, .string("ins_lpm_contract_301")), "project_ref": projectRef,
                "plugin": .enforced(.string, .string("Channel EQ")),
                "plugin_id": .enforced(.string, .string("logic.stock.effect.channel_eq")),
                "plugin_name": .enforced(.string, .string("Channel EQ")),
                "track": .enforced(.integer, .int(0)), "insert": .enforced(.integer, .int(0)),
                "project_expected_path": .enforced(.string, .string("/tmp/lpm-301.logicx")),
            ], required: [["target_ref"]]),
            "plugins.plan_parameter_changes": .init(params: [
                "target_ref": .enforced(.string, .string("ins_lpm_contract_955")), "project_ref": projectRef,
                "changes": .enforced(.array, .array([.object(["param": "threshold", "value": .int(38), "unit": "normalized"])])),
                "plugin": .enforced(.string, .string("Compressor")),
                "plugin_id": .enforced(.string, .string("logic.stock.effect.compressor")),
                "plugin_name": .enforced(.string, .string("Compressor")),
                "track": .enforced(.integer, .int(0)), "insert": .enforced(.integer, .int(6)),
            ], required: [["target_ref"], ["changes"]]),
            "plugins.get_parameters_verified": .init(params: [
                "target_ref": .enforced(.string, .string("ins_lpm_contract_955")), "project_ref": projectRef,
                "insert": .enforced(.integer, .int(6)),
                "compare_to": .enforced(.array, .array([.object(["param": "Ratio", "control": .double(0.4), "display": "3.9:1"])])),
            ], required: [["target_ref"]]),
            "plugins.apply_parameters_verified": .init(params: [
                "target_ref": .enforced(.string, .string("ins_lpm_contract_955")), "project_ref": projectRef,
                "insert": .enforced(.integer, .int(6)), "idempotency_key": .enforced(.string, .string("lpm-955")),
                "changes": .enforced(.array, .array([.object(["param": "ratio", "value": .double(4), "unit": ":1"])])),
                "reset": .enforced(.boolean, .bool(true)), "confirmed": .enforced(.boolean, .bool(true)),
                "recommendation": .enforced(.object, .object(["artifact_fingerprint": "sha256:0"])),
            ], required: [["target_ref"], ["idempotency_key"], ["changes", "reset"]]),
            "plugins.undo_parameters_verified": .init(params: [
                "target_ref": .enforced(.string, .string("ins_lpm_contract_955")), "project_ref": projectRef,
                "insert": .enforced(.integer, .int(6)), "idempotency_key": .enforced(.string, .string("lpm-955")),
            ], required: [["target_ref"], ["idempotency_key"]]),
            "plugins.set_bypass_verified": .init(params: [
                "target_ref": .enforced(.string, .string("mix_lpm_contract_291")), "project_ref": projectRef,
                "slot": index(2), "bypassed": .enforced(.boolean, .bool(true)),
            ], required: [["target_ref"], ["slot"], ["bypassed"]]),
            "plugins.insert_verified": .init(params: pluginWriteRules(["insert", "slot", "plugin", "plugin_id", "plugin_name", "mode", "project_expected_path", "track"])
                .merging([
                    "expected_name": .unconstrained("corroborates a bare track index, which is refused without it "
                                                    + "(index_binding_corroboration_required); a text value beside a "
                                                    + "target_ref is refused as invalid_params (two bindings)",
                                                    sample: .string("Track 1")),
                    "target_ref": targetRef, "project_ref": projectRef,
                ]) { _, new in new },
                required: [["track", "target_ref"], ["insert", "slot", "target_ref"], ["plugin", "plugin_id", "plugin_name"],
                           ["expected_name", "target_ref"], ["mode"], ["project_expected_path"]]),
            "plugins.set_eq_band_verified": .init(params: pluginWriteRules(["band", "insert", "mode", "parameter", "project_expected_path", "track", "unit", "value"],
                                                                         reasons: channelEQReasons)
                .merging(["target_ref": targetRef, "project_ref": projectRef]) { _, new in new },
                required: [["track", "target_ref"], ["insert", "target_ref"], ["band"], ["parameter"], ["value"],
                           ["unit"], ["mode"], ["project_expected_path"]]),
            "plugins.set_param_verified": .init(params: pluginWriteRules(["insert", "mode", "param", "plugin", "plugin_id", "plugin_name", "project_expected_path", "track", "unit", "value"])
                .merging(["target_ref": targetRef, "project_ref": projectRef]) { _, new in new },
                required: [["track", "target_ref"], ["insert", "target_ref"], ["plugin", "plugin_id", "plugin_name"], ["param"],
                           ["value"], ["mode"], ["project_expected_path"]]),

            // logic_project
            "project.save": .init(params: ["path": .enforced(.scalar, .string("/tmp/lpm-957.logicx")), "project_ref": projectRef], required: []),
            "project.quit": .init(params: ["confirmed": .enforced(.boolean, .bool(false)), "saving": .enforced(.string, .string("no"))], required: []),
            "project.close": .init(params: [
                "confirmed": .enforced(.boolean, .bool(false)),
                "path": .enforced(.scalar, .string("/tmp/lpm-957.logicx")), "project_ref": projectRef,
                "saving": .enforced(.string, .string("no")),
            ], required: []),
            "project.open": .init(params: ["confirmed": .enforced(.boolean, .bool(false)), "path": .enforced(.scalar, .string("/tmp/lpm-957.logicx"))],
                                  required: [["path"]]),
            "project.save_as": .init(params: ["confirmed": .enforced(.boolean, .bool(false)), "path": .enforced(.scalar, .string("/tmp/lpm-957.logicx"))],
                                     required: [["path"]]),
            // #1695: ProjectBounce.parse checks every value and refuses before any dialog opens.
            "project.bounce": .init(params: [
                "path": .unconstrained("an open project; the one this session last opened or read when absent", sample: .string("/tmp/lpm-957.logicx")),
                "project_ref": projectRef,
                "output_dir": .unconstrained("an existing absolute folder, checked by ProjectBounce.parse", sample: .string("/tmp")),
                "filename": .unconstrained("a plain file name, checked by ProjectBounce.parse", sample: .string("lpm-957-bounce")),
                "file_type": .unconstrained("wav, aiff or caf, checked by ProjectBounce.parse", sample: .string("wav")),
                "bit_depth": .unconstrained("16, 24 or 32f, checked by ProjectBounce.parse", sample: .string("24")),
                "sample_rate": .unconstrained("a rate Logic offers, checked by ProjectBounce.parse", sample: .int(48_000)),
                "range": .unconstrained("project or cycle, checked by ProjectBounce.parse"),
                "overwrite": .unconstrained("refuse, replace or unique, checked by ProjectBounce.parse"),
                "timeout_seconds": .unconstrained("5 to 270 seconds, checked by ProjectBounce.parse"),
            ], required: [["output_dir"], ["filename"], ["file_type"], ["bit_depth"], ["sample_rate"]]),
            "project.cleanup_apply": .init(params: [
                "confirmed": .enforced(.boolean, .bool(true)),
                "step_id": .unconstrained("read as text; one alias that does not read as text is skipped for the other", sample: .string("s1")),
                "stepId": .unconstrained("read as text; one alias that does not read as text is skipped for the other", sample: .string("s1")),
                "name": .unconstrained("read as text when names is absent"),
                "new_name": .unconstrained("read as text when names is absent"),
                "names": .unconstrained("an array of strings or comma-separated text; checked against the plan step"),
            ], required: [["step_id", "stepId"], ["confirmed"]]),
            "project.organize_plan": .init(params: [
                "detail": .enforced(.string, .string("changes"), allowed: ["changes"]),
                "capture_current": .enforced(.boolean, .bool(true)),
                "snapshot_id": .enforced(.string, .string("snap_probe")),
                "path": .unconstrained("an absolute .logicx path of a closed project; instead of snapshot_id", sample: .string("/tmp/lpm-1688.logicx")),
                "overrides": .unconstrained("checked by SessionOrganizePlanner.parseOverrides, with path by OfflineOrganize.parseOptions"),
                "group_colors": .unconstrained("group names to palette names or indices 1-96"),
                "group_order": .unconstrained("unique groups except other, in order"),
                "exclude": .unconstrained("up to 256 unique track references or, with path, channel labels"),
                "order": .unconstrained("with path: channel labels in the wanted order"),
                "steps": .unconstrained("any of name, color, order, stack; all when left out"),
                "stack_type": .unconstrained("folder (default) or summing"),
            ], required: [["snapshot_id", "path", "capture_current"]]),
            // #1906 phase 3: OfflineProjectEditor.parse checks every edit and refuses before any write.
            "project.offline_read": .init(params: [
                "path": .unconstrained("an existing absolute .logicx path", sample: .string("/tmp/lpm-1906.logicx")),
                "midi_region": .unconstrained("a unique MIDI region name to export; needs midi_destination", sample: .string("Beat A")),
                "midi_destination": .unconstrained("a new absolute .mid path; needs midi_region", sample: .string("/tmp/lpm-1906.mid")),
            ], required: [["path"]], dependentRequired: ["midi_region": ["midi_destination"], "midi_destination": ["midi_region"]]),
            "project.tempo_mode": .init(params: [
                "mode": .enforced(.string, .string("adapt"), allowed: ProjectTempoMode.allCases.map(\.parameter)),
                "confirmed": .enforced(.boolean, .bool(true)),
            ], required: [], dependentRequired: ["mode": ["confirmed"], "confirmed": ["mode"]]),
            "project.set_tempo_event": .init(params: [
                "generation": .enforced(.string, .string("tempo_probe")),
                "path": .enforced(.string, .string("/tmp/Tempo.logicx")),
                "position": .enforced(.string, .string("1 1 1 1 ")),
                "events": .enforced(.array, .array([.object(["position": .string("1 1 1 1 "), "tempo": .int(120), "smpte": .string("01:00:00:00.00")])])),
                "bpm": .enforced(.number, .double(140.1)),
                "confirmed": .enforced(.boolean, .bool(true)),
            ], required: [["generation"], ["path"], ["position"], ["events"], ["bpm"], ["confirmed"]]),
            "project.offline_edit": .init(params: [
                "confirmed": .enforced(.boolean, .bool(true)),
                "source": .unconstrained("an existing absolute .logicx path saved by the current Logic; for mode new, the template (a path or a name in the Project Templates folder)", sample: .string("/tmp/lpm-1906.logicx")),
                "destination": .unconstrained("a new absolute .logicx path the tool creates; omit only with owned: true",
                                              sample: .string("/tmp/lpm-1906-edited.logicx")),
                "owned": .unconstrained("true replaces source once a copy with the edit is verified and keeps the previous source as backup; only a project an earlier offline_edit created",
                                        sample: .bool(true)),
                "edits": .enforced(.array, .array([.object(["field": .string("tempo"), "value": .int(120)])])),
                "mode": .unconstrained("edit (default), save_as, new, session_repair or organize; checked by OfflineProjectEditor.projectMode",
                                       sample: .string("save_as")),
                "repair_plan": .unconstrained("mode session_repair: the plan object plan_session_repair returned, checked against its digest"),
                "organize_plan": .unconstrained("mode organize or session_repair: the apply.organize_plan object organize_plan returned, checked against the file"),
            ], required: [["source"], ["confirmed"], ["destination", "owned"], ["edits", "mode"]]),
            "project.inspect_session": .init(params: [
                "snapshot_id": .unconstrained("a value that is not a string is read as no snapshot"),
                "allow_ui_navigation": .enforced(.boolean, .bool(false)),
                "scope": .unconstrained("checked by the inspection request's own parse"),
                "domains": .unconstrained("checked by the inspection request's own parse"),
                "project_ref": projectRef,
            ], required: []),
            "project.plan_session_repair": .init(params: Dictionary(uniqueKeysWithValues: [
                "plan_id", "digest", "snapshot_id", "policy", "names", "on_ambiguity", "allow_create_aux",
                "allow_stack_membership_change", "allow_replace_send",
            ].map { ($0, ParamRule.unconstrained("checked by the repair planner's own parse, which refuses combinations as well as types",
                                                  sample: Self.planSessionRepairSamples[$0])) }),
                // A retained plan by id, or a retained inspection with a policy to plan from.
                required: [["plan_id", "snapshot_id+policy"]]),
            "project.apply_session_repair": .init(params: [
                "plan_id": .unconstrained("checked against the retained canonical plan", sample: .string("plan_unavailable")),
                "digest": .unconstrained("checked against the exact retained digest", sample: .string(String(repeating: "0", count: 64))),
                "confirmed": .unconstrained("must be exactly true before execution", sample: .bool(true)),
                "idempotency_key": .unconstrained("checked by the Saga wire key parser", sample: .string("repair-957")),
            ], required: [["plan_id"], ["digest"], ["confirmed"], ["idempotency_key"]]),

            // logic_system: the saga commands validate their own wire format (they are opted out of
            // the generic unknown-parameter gate).
            "system.saga_preflight": .init(params: ["idempotency_key": .enforced(.string, .string("k-957")), "steps": .enforced(.array, .array([]))],
                                           required: [["idempotency_key"], ["steps"]]),
            "system.saga_execute": .init(params: ["idempotency_key": .enforced(.string, .string("k-957")), "steps": .enforced(.array, .array([])),
                "confirmed_plan_hash": .enforced(.string, .string(String(repeating: "a", count: 64)))],
                                         required: [["idempotency_key"], ["steps"]]),
            "system.saga_status": .init(params: ["idempotency_key": .enforced(.string, .string("k-957"))], required: [["idempotency_key"]]),
            "system.saga_cancel": .init(params: ["idempotency_key": .enforced(.string, .string("k-957"))], required: [["idempotency_key"]]),
        ]
        for op in ["export_plan", "export_run", "export_resume"] {
            var params = Dictionary(uniqueKeysWithValues: [
                "artifact", "artifacts", "collision_policy", "kind", "naming_policy", "outputRoot", "output_root",
                "path", "project", "projects",
            ].map { ($0, ParamRule.unconstrained("checked by ProjectExportPlanner.plan, whose refusals are not yet recorded by kind",
                                                 sample: exportSamples[$0])) })
            params["bit_depth"] = .unconstrained("16, 24 or 32f, checked by ProjectBounce.parseSettings")
            params["sample_rate"] = .unconstrained("a rate Logic offers, checked by ProjectBounce.parseSettings")
            params["range"] = .unconstrained("project or cycle, checked by ProjectBounce.parseSettings")
            if op != "export_plan" { params["confirmed"] = .enforced(.boolean, .bool(false)) }
            // The planner refuses a request with no project or no output folder as invalid_params
            // (ProjectExportPlanner.projectPaths and .outputRoot; #1104 review R3, R3-01).
            contracts["project.\(op)"] = .init(params: params,
                                               required: [["projects", "project", "path"], ["output_root", "outputRoot"]])
        }
        for (tool, ops) in [("tracks", ["mute", "solo", "arm"])] {
            for op in ops {
                contracts["\(tool).\(op)"] = .init(params: [
                    "index": index(), "track": index(), "target_ref": targetRef, "project_ref": projectRef,
                    "enabled": .enforced(.booleanLike, .bool(true)),
                ], required: [indexGroup])
            }
        }
        contracts["tracks.arm_only"] = .init(params: [
            "index": index(), "track": index(), "target_ref": targetRef, "project_ref": projectRef,
        ], required: [indexGroup])
        return Dictionary(uniqueKeysWithValues: contracts.map { key, value in
            guard let id = OperationID(rawValue: key) else {
                preconditionFailure("#957 parameter contract names no operation: \(key)")
            }
            return (id, value)
        })
    }()
}
