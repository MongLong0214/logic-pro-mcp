import Foundation
@testable import LogicProMCP

// #373 Phase A — realistic per-operation payloads.
//
// Each entry is a faithful sample of what the operation's dispatcher actually
// emits (shapes read from the handlers, not invented). One source of truth,
// used three ways:
//   1. happy-path assertions — the oracle passes a realistic payload;
//   2. the mutation harness — every constraint is corrupted and must fail;
//   3. QualificationRunnerTests' canned drive responses, so the runner's
//      classification counts are exercised against the same shapes.
//
// `customMutants` carries hand-written corruptions for `.custom` oracles, whose
// checks the generic mutator cannot derive from a constraint list.

/// What a hand-written corruption is meant to prove. Counting mutants is
/// gameable — four garbage strings would "cover" an oracle while proving only
/// that it rejects garbage. The harness requires each KIND, so every custom
/// oracle must demonstrate it rejects a payload that parses perfectly well and
/// is merely WRONG.
enum CustomMutantKind: String, CaseIterable {
    /// Unparseable or structurally absent — proves the oracle rejects noise.
    case malformed
    /// Parses fine, well-formed, violates a load-bearing semantic clause.
    case wellFormedButWrong
    /// Response is fine; the readback disagrees with it. Only meaningful for
    /// oracles that actually compare the two payloads.
    case readbackDivergence
}

struct CustomMutant {
    let kind: CustomMutantKind
    let response: String
    /// Replaces the fixture readback — required for `.readbackDivergence`.
    let readbackOverride: String?

    init(_ kind: CustomMutantKind, _ response: String, readbackOverride: String? = nil) {
        self.kind = kind
        self.response = response
        self.readbackOverride = readbackOverride
    }
}

struct SemanticOracleFixture {
    let response: String
    let readback: String
    /// Corruptions that MUST make the oracle fail. Only required for `.custom`
    /// oracles; declarative oracles are mutated generically from constraints.
    let customMutants: [CustomMutant]

    init(response: String, readback: String, customMutants: [CustomMutant] = []) {
        self.response = response
        self.readback = readback
        self.customMutants = customMutants
    }

    var responseData: Data { Data(response.utf8) }
    var readbackData: Data { Data(readback.utf8) }
}

enum SemanticOracleFixtures {
    // Contract fixture only, not native export or import-comparison evidence.
    static let nativeTrackMIDI = SemanticOracleFixture(response: #"{"success":true,"verified":true,"state":"A","provider":"native_whole_project_smf_export","verification_scope":"export_artifact_and_track_binding","timing_origin":"smf_tick_zero","project_timeline_mapping":"unproven","import_comparison":"not_performed","smf_format":1,"ppq":480,"smf_track_count":2,"project_ref":"prj_fixture","target_ref":"trk_fixture","notes":[],"path":"/tmp/track.mid"}"#, readback: "{}")
    static let health = """
        {"logic_pro_running":true,"logic_pro_version":"11.2",\
        "logic_pro_bundle_id":"com.apple.logic10","logic_pro_variant":"desktop",\
        "logic_pro_ui_locale":"en-US","process_metadata_resolved":true,\
        "logic_pro_variants":[]}
        """

    static let operationsCatalog = """
        {"schema_version":1,"generated_at":"1970-01-01T00:16:40Z",\
        "operation_count":1,"operations":[]}
        """

    static let seededTraceID = "lpmcp_00000000-0000-0000-0000-000000000000"

    static let systemHelpText = """
        logic_system commands:
          health            -> {} — Channel status + cache info
          permissions       -> {} — macOS permission status
          refresh_cache     -> {} — Force AX re-poll
          export_support_bundle -> { dir?: String } — Write privacy-safe local diagnostics
          list_recent_traces -> { limit?: Int } — List recent in-process operation traces
          get_trace         -> { trace_id: String } — Read one in-process operation trace
          clear_traces      -> { confirmed: Bool } — Clear diagnostic evidence
          saga_preflight    -> { steps: [step], idempotency_key: String } — writes 0
          saga_execute      -> { steps: [step], idempotency_key: String } — Execute ordered steps
          saga_status       -> { idempotency_key: String } — Read the session journal
          saga_cancel       -> { idempotency_key: String } — Request cancellation
          help              -> { category: String } — Param docs per category

        Categories: transport, tracks, mixer, midi, edit, navigate, project, audio, plugins, system

        Read health via resource: logic://system/health
        """

    // Shape fixture only: these mock fingerprints are not content-provenance evidence.
    // Use the real encoder over generated silence so unavailable-band keys and complete
    // semantics stay realistic. File binding and numerical checks use dispatcher fixtures.
    private static let spectrumComparison = { () -> SemanticOracleFixture in
        func analysis(_ reference: String) -> SpectralAnalysisResult {
            AudioFeatureExtractionEngine.analyze(
                channels: [[Double](repeating: 0, count: 8_192)], sampleRate: 48_000,
                analysisRef: reference, artifactFingerprint: "sha256:" + String(repeating: "0", count: 64)
            )
        }
        let comparison = try? SpectralComparisonResult(
            before: analysis("audio.compare_spectra.before"), after: analysis("audio.compare_spectra.after")
        )
        return SemanticOracleFixture(response: comparison.map { encodeJSON($0) } ?? "{}", readback: health)
    }()

    private static let parameterRead: SemanticOracleFixture = {
        func response(raw: Any = 51.0, writeAttempted: Bool = false) -> String {
            HonestContract.encodeV2StateA(extras: [
                "operation": "logic_plugins.get_param_verified",
                "target_identity": ["track_index": 0, "insert": 6, "plugin_id": "logic.stock.effect.compressor"],
                "target_ref": "ins_00000000-0000-0000-0000-000000000955",
                "target_fingerprint": "0:4:Bass|insert=6|plugin=logic.stock.effect.compressor",
                "param": "threshold", "observed_raw": raw, "raw_unit": "normalized",
                "observed_display": "51 %", "display_read_status": "read",
                "parameter_read_status": "read", "observation_scope": "current_insert_parameter",
                "verify_source": "ax_plugin_window", "write_attempted": writeAttempted,
            ])
        }
        return SemanticOracleFixture(response: response(), readback: "{}", customMutants: [
            .init(.malformed, "{}"),
            .init(.wellFormedButWrong, response(raw: true)),
            .init(.wellFormedButWrong, response(writeAttempted: true)),
        ])
    }()

    private static let hostParameterManifestRead: SemanticOracleFixture = {
        let refusedRow: [String: Any] = [
            "row_index": 0,
            "observed_label": "Compressor",
            "control_roles": [String](),
            "observed_raw_value": NSNull(),
            "value_description": NSNull(),
            "value_is_settable": NSNull(),
            "classification": "refused_no_control",
        ]
        let readableRow: [String: Any] = [
            "row_index": 1,
            "observed_label": "Limiter On",
            "control_roles": ["AXCheckBox"],
            "observed_raw_value": true,
            "value_description": "1",
            "value_is_settable": true,
            "classification": "parameter_readable_AXCheckBox",
        ]
        let parameter: [String: Any] = [
            "parameter_ref": "controls_view_row_1",
            "name": "Limiter On",
            "value_kind": "normalizedReadbackOnly",
            "control_role": "AXCheckBox",
            "page": 0,
            "index": 1,
        ]
        let malformedValueRow = readableRow.merging([
            "observed_raw_value": ["not", "a", "scalar"],
        ]) { _, new in new }
        let noControlRowWithRawValue = refusedRow.merging([
            "observed_raw_value": true,
        ]) { _, new in new }
        let ambiguousControlRowWithRawValue = refusedRow.merging([
            "control_roles": ["AXSlider", "AXSlider"],
            "observed_raw_value": 0.5,
            "classification": "refused_ambiguous_control_AXSlider,AXSlider",
        ]) { _, new in new }
        let ambiguousLabelRowWithRawValue = refusedRow.merging([
            "observed_label": NSNull(),
            "control_roles": ["AXSlider", "AXSlider"],
            "observed_raw_value": 0.5,
            "classification": "refused_ambiguous_label",
        ]) { _, new in new }
        let extras: [String: Any] = [
            "operation": "logic_plugins.get_host_parameter_manifest",
            "target_ref": "ins_00000000-0000-0000-0000-000000000306",
            "target_fingerprint": "0:4:Bass|insert=6|plugin=Raum",
            "target_identity": ["track_index": 0, "insert": 6, "plugin_id": "Raum",
                                "acquired_mixer_strip_index": 2, "strip_binding_source": "ax_unique_track_and_strip_name"],
            "provider": "controls_view_ax",
            "plugin_name": "Raum",
            "build_fingerprint": "raum-build-unverified",
            "build_fingerprint_source": "caller_expected_unverified",
            "ui_signature_fingerprint": "ui-signature-fixture",
            "manifest_fingerprint": "manifest-fixture",
            "approved": false,
            "write_qualified": false,
            "complete": true,
            "parameters": [parameter],
            "parameter_count": 1,
            "row_observations": [refusedRow, readableRow],
            "row_observation_count": 2,
            "refused_row_count": 1,
            "identity_evidence": [
                "plugin_name": "Raum",
                "plugin_name_source": "directWindowStaticText",
                "window_title": "Raum",
                "direct_static_text_values": ["Raum"],
                "observed_window_ax_identifier": NSNull(),
                "canonical_plugin_identifier": NSNull(),
            ],
            "canonical_plugin_identifier": NSNull(),
            "write_attempted": false,
        ]
        func response(_ changes: [String: Any] = [:]) -> String {
            HonestContract.encodeV2StateA(extras: extras.merging(changes) { _, new in new })
        }
        return SemanticOracleFixture(response: response(), readback: "{}", customMutants: [
            .init(.malformed, "{}"),
            .init(.wellFormedButWrong, response(["target_identity": [String: Any]()])),
            .init(.wellFormedButWrong, response(["target_ref": ""])),
            .init(.wellFormedButWrong, response(["build_fingerprint_source": "host_verified"])),
            .init(.wellFormedButWrong, response(["approved": true])),
            .init(.wellFormedButWrong, response(["write_qualified": true])),
            .init(.wellFormedButWrong, response(["write_attempted": true])),
            .init(.wellFormedButWrong, response(["parameters": [Any]()])),
            .init(.wellFormedButWrong, response(["row_observations": [readableRow]])),
            .init(.wellFormedButWrong, response([
                "row_observations": [refusedRow, malformedValueRow],
            ])),
            .init(.wellFormedButWrong, response([
                "row_observations": [noControlRowWithRawValue, readableRow],
            ])),
            .init(.wellFormedButWrong, response([
                "row_observations": [ambiguousControlRowWithRawValue, readableRow],
            ])),
            .init(.wellFormedButWrong, response([
                "row_observations": [ambiguousLabelRowWithRawValue, readableRow],
            ])),
            .init(.wellFormedButWrong, response(["refused_row_count": 0])),
            .init(.wellFormedButWrong, response([
                "target_identity": ["track_index": 0, "insert": 6, "plugin_id": "Other",
                                    "acquired_mixer_strip_index": 2, "strip_binding_source": "ax_unique_track_and_strip_name"],
                "target_fingerprint": "0:4:Bass|insert=6|plugin=Other",
            ])),
            .init(.wellFormedButWrong, response([
                "target_fingerprint": "0:4:Bass|insert=6|plugin=Other",
            ])),
            .init(.wellFormedButWrong, response([
                "canonical_plugin_identifier": "Other",
                "identity_evidence": [
                    "plugin_name": "Raum",
                    "plugin_name_source": "directWindowStaticText",
                    "window_title": "Raum",
                    "direct_static_text_values": ["Raum"],
                    "observed_window_ax_identifier": NSNull(),
                    "canonical_plugin_identifier": "Other",
                ],
            ])),
        ])
    }()

    // Independently constructed protocol fixture; not native qualification evidence.
    private static let channelEQStateRead: SemanticOracleFixture = {
        func field(_ raw: Any, _ unit: String, _ display: Any = NSNull()) -> [String: Any] {
            ["read_status": "read", "observed_raw": raw, "raw_unit": unit,
             "observed_display": display, "display_read_status": display is NSNull ? "absent" : "read"]
        }
        let notApplicable: [String: Any] = ["read_status": "not_applicable", "observed_raw": NSNull(),
            "raw_unit": NSNull(), "observed_display": NSNull(), "display_read_status": "not_applicable"]
        let names = ["Low Cut", "Low Shelf", "Peak 1", "Peak 2", "Peak 3", "Peak 4", "High Shelf", "High Cut"]
        let roles = ["highPass", "lowShelf", "parametric1", "parametric2", "parametric3", "parametric4", "highShelf", "lowPass"]
        let bands: [[String: Any]] = names.enumerated().map { index, name in
            let cut = index == 0 || index == 7
            return ["band": index + 1, "name": name, "filter_role": roles[index],
                    "frequency": field(240.0, "raw_ax_value", "100 Hz"),
                    "q": field(40.0, "raw_ax_value", "1.00"), "enabled": field(index != 7, "boolean"),
                    "gain": cut ? notApplicable : field(240.0, "raw_ax_value", "0.0 dB"),
                    "slope": cut ? field("24 dB/Oct", "host_choice_text", "24 dB/Oct") : notApplicable]
        }
        let extras: [String: Any] = [
            "operation": "logic_plugins.get_channel_eq_state_verified", "bands": bands,
            "complete": true, "partial_reasons": [String](), "snapshot_atomic": false,
            "observation_scope": "current_insert_eight_band_raw_and_host_display",
            "target_ref": "ins_00000000-0000-0000-0000-000000000301", "target_fingerprint": "test_eq_slot",
            "target_identity": ["track_index": 0, "insert": 0, "plugin_id": "logic.stock.effect.channel_eq"],
            "verify_source": "ax_plugin_window", "write_attempted": false,
            "plugin_enabled": field(true, "boolean"),
            "plugin_bypass": field(false, "boolean").merging(["derived_from": "host_plugin_enabled"]) { _, new in new },
        ]
        func response(_ changes: [String: Any] = [:]) -> String {
            HonestContract.encodeV2StateA(extras: extras.merging(changes) { _, new in new })
        }
        var missingDisplay = bands
        missingDisplay[1]["frequency"] = field(240.0, "raw_ax_value")
        var booleanRaw = bands
        booleanRaw[2]["frequency"] = field(true, "raw_ax_value", "100 Hz")
        return SemanticOracleFixture(response: response(), readback: "{}", customMutants: [
            .init(.malformed, "{}"),
            .init(.wellFormedButWrong, response(["bands": Array(bands.dropLast())])),
            .init(.wellFormedButWrong, response(["bands": missingDisplay])),
            .init(.wellFormedButWrong, response(["bands": booleanRaw])),
            .init(.wellFormedButWrong, response(["complete": false])),
            .init(.wellFormedButWrong, response(["write_attempted": true])),
            .init(.wellFormedButWrong, response(["snapshot_atomic": true])),
            .init(.wellFormedButWrong, response(["plugin_bypass": field(true, "boolean")])),
            .init(.wellFormedButWrong, response(["target_identity": ["track_index": 0, "insert": 0,
                "plugin_id": "logic.stock.effect.compressor"]])),
        ])
    }()

    private static func parameterList(_ rows: [[String: Any]]) -> String {
        HonestContract.encodeV2StateA(extras: [
            "operation": "logic_plugins.get_parameters_verified", "verify_source": "osc_echo", "complete": true,
            "write_attempted": false, "parameters": rows,
        ])
    }

    private static func compressorAdvice(_ changes: String, refusal: String = "null") -> String {
        "{\"changes\":[\(changes)],\"noSafeRecommendation\":\(refusal),\"analysis\":{\"artifactFingerprint\":\"sha256:ab\"}}"
    }

    private static let compressorRows = ["ratio", "threshold", "attack", "release", "auto_release", "auto_gain", "makeup"]
        .map { "{\"param\":\"\($0)\",\"value\":3,\"unit\":\"ms\",\"reason\":\"r\"}" }

    static let byOperationID: [OperationID: SemanticOracleFixture] = [
        .audioRecommendCompressor: SemanticOracleFixture(
            response: compressorAdvice(compressorRows.joined(separator: ",")), readback: "{}", customMutants: [
                .init(.malformed, "not json"),
                .init(.wellFormedButWrong, compressorAdvice("")),
                .init(.wellFormedButWrong, compressorAdvice(compressorRows.joined(separator: ","), refusal: "\"too quiet\"")),
                .init(.wellFormedButWrong, compressorAdvice(compressorRows[0])),
            ]),
        .pluginsGetHostParameterManifest: hostParameterManifestRead,
        .pluginsPlanParameterChanges: SemanticOracleFixture(response: HonestContract.encodeV2StateA(extras: [
            "operation": "logic_plugins.plan_parameter_changes", "complete": true,
            "observation_scope": "requested_supported_subset", "atomic_snapshot": false,
            "application_authorized": false, "write_attempted": false,
            "target_ref": "ins_00000000-0000-0000-0000-000000000955", "target_fingerprint": "synthetic-plan-fixture",
            "target_identity": ["track_index": 0, "insert": 6, "plugin_id": "logic.stock.effect.compressor"],
            "entries": [["param": "threshold", "raw_unit": "normalized", "requested_value": 38.0,
                "observed_before": 51.0, "delta": -13.0, "status": "change",
                "requested": ["param": "threshold", "value": 38, "unit": "normalized"],
                "read_observations": [["bookend": "initial"], ["bookend": "final"]]]],
        ]), readback: "{}", customMutants: [
            .init(.malformed, "{}"),
            .init(.wellFormedButWrong, HonestContract.encodeV2StateA(extras: ["complete": false])),
        ]),
        .pluginsGetParametersVerified: SemanticOracleFixture(response: parameterList([
            ["param": "CirctTyp", "position": 1, "control": 0.0, "display": "Platinum"],
            ["param": "Thrs", "position": 2, "control": 0.65, "display": "-17.5 dB"],
        ]), readback: "{}", customMutants: [
            .init(.malformed, "{}"),
            .init(.wellFormedButWrong, parameterList([])),
            .init(.wellFormedButWrong, parameterList([["param": "Thrs", "position": 2, "control": 1.5, "display": "0.0 dB"]])),
            .init(.wellFormedButWrong, parameterList([["param": "Thrs", "position": 2, "control": 0.5, "display": "-25.0 dB"],
                                                      ["param": "Ratio", "position": 2, "control": 0.5, "display": "5.0:1"]])),
        ]),
        .pluginsGetChannelEQStateVerified: channelEQStateRead,
        .pluginsGetParamVerified: parameterRead,
        .audioCompareSpectra: spectrumComparison,
        .systemDoctor: SemanticOracleFixture(
            response: "Server check\nLogic answered in 40 ms.\nThe setup is fine: permissions, keyboard and Logic all answered.",
            readback: health,
            customMutants: [
                .init(.malformed, "{}"),
                .init(.wellFormedButWrong, "Secret client · Server check\nLogic answered.\nNo action needed."),
                .init(.wellFormedButWrong, "Codex · Server check\nLogic answered.")
            ]),
        .systemPermissions: SemanticOracleFixture(
            response: """
                Accessibility: granted
                Automation (Logic Pro): granted
                Automation (System Events): granted
                PostEvent (CGEvent): granted
                """,
            readback: health,
            customMutants: [
                .init(.malformed, ""),
                .init(.malformed, "{\"state\":\"A\",\"permissions\":[]}"),
                // A permission line silently dropped — reads as a normal
                // summary, but System Events is unaccounted for.
                .init(.wellFormedButWrong, """
                    Accessibility: granted
                    Automation (Logic Pro): granted
                    PostEvent (CGEvent): granted
                    """),
                // A label outside the closed state set.
                .init(.wellFormedButWrong, """
                    Accessibility: probably fine
                    Automation (Logic Pro): granted
                    Automation (System Events): granted
                    PostEvent (CGEvent): granted
                    """),
                // FIX-5 regression guard: a prefix match would have accepted
                // this "granted"-prefixed impostor label.
                .init(.wellFormedButWrong, """
                    Accessibility: granted_evil
                    Automation (Logic Pro): granted
                    Automation (System Events): granted
                    PostEvent (CGEvent): granted
                    """),
            ]
        ),
        .systemRefreshCache: SemanticOracleFixture(
            response: "State refresh completed via AX fallback poller.",
            readback: health,
            customMutants: [
                .init(.malformed, ""),
                .init(.malformed, "{\"state\":\"A\"}"),
                // Plausible prose that is not one of the two legal sentences.
                .init(.wellFormedButWrong, "State refresh maybe happened."),
                // One character short of the real sentence.
                .init(.wellFormedButWrong, "State refresh completed via AX fallback poller"),
            ]
        ),
        .systemHelp: SemanticOracleFixture(
            response: systemHelpText,
            readback: operationsCatalog,
            customMutants: [
                .init(.malformed, ""),
                // Wrong category section — the probe asked for "system", so
                // this is a real help document that ignored the parameter.
                .init(.wellFormedButWrong, "logic_transport commands:\n  play -> {}"),
                // A documented command silently dropped from the section.
                .init(.wellFormedButWrong, systemHelpText.replacingOccurrences(
                    of: "  saga_status       -> { idempotency_key: String } — Read the session journal\n",
                    with: ""
                )),
                // The category enumeration drifted out of lockstep.
                .init(.wellFormedButWrong, systemHelpText.replacingOccurrences(
                    of: "Categories: transport, tracks, mixer, midi, edit, navigate, project, audio, plugins, system",
                    with: "Categories: transport, tracks"
                )),
            ]
        ),
        .systemDialogState: SemanticOracleFixture(
            response: #"{"operation":"system.dialog_state","open":false,"success":true,"state":"A","write_attempted":false}"#,
            readback: operationsCatalog
        ),
        .systemListRecentTraces: SemanticOracleFixture(
            response: """
                {"traces":[{"trace_id":"\(seededTraceID)",\
                "operation_id":"system.saga_execute","phase_count":2,\
                "readback_state":"C"}]}
                """,
            readback: operationsCatalog
        ),
        .systemGetTrace: SemanticOracleFixture(
            response: """
                {"trace_id":"\(seededTraceID)","operation_id":"system.saga_execute",\
                "events":[{"phase":"request.received","timestamp":"0.0","attributes":{}},\
                {"phase":"result.emitted","timestamp":"1.0","attributes":{}}]}
                """,
            readback: operationsCatalog
        ),
        .systemClearTraces: SemanticOracleFixture(
            response: """
                {"success":true,"receipt_path":"/tmp/logic-pro-mcp/trace-receipt.jsonl",\
                "cleared_trace_count":3}
                """,
            readback: operationsCatalog
        ),
        .systemSagaPreflight: SemanticOracleFixture(
            response: """
                {"journal_scope":"session",\
                "journal_persistence":"cleared_on_server_session_end",\
                "journal_survives_process_restart":false,"ok":true,"issues":[],\
                "before_state_availability":[],"writes_performed":0}
                """,
            readback: health
        ),
        .systemSagaStatus: SemanticOracleFixture(
            response: """
                {"journal_scope":"session",\
                "journal_persistence":"cleared_on_server_session_end",\
                "journal_survives_process_restart":false,\
                "idempotency_key":"qualification-read-probe",\
                "record":{"status":"completed","outcome":{"state":"A"}}}
                """,
            readback: health
        ),
        .pluginsGetInventory: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","hc_schema":2,\
                "operation":"logic_plugins.get_inventory","track":0,\
                "plugins_source":"ax","plugins_fetched_at":"1970-01-01T00:00:00Z",\
                "plugins_unknown_reason":null,"mixer_reveal_attempted":false,\
                "mixer_reveal_strategies":[],"complete":true,"plugins":[]}
                """,
            readback: "{\"channel_strips\":[]}"
        ),
        .projectIsRunning: SemanticOracleFixture(
            response: "true",
            readback: "{\"cache_age_sec\":1.0,\"fetched_at\":null,\"ax_occluded\":false,"
                + "\"source\":\"ax_live\",\"data\":{\"name\":\"Untitled\",\"trackCount\":0}}",
            customMutants: [
                .init(.malformed, ""),
                .init(.malformed, "yes"),
                // Parses as JSON, but a quoted string is not a boolean literal.
                .init(.wellFormedButWrong, "\"true\""),
                // Parses as JSON, but the contract is a bare scalar, not an
                // envelope — a client reading this gets a truthy object either way.
                .init(.wellFormedButWrong, "{\"running\":true}"),
                .init(.wellFormedButWrong, "True"),
            ]
        ),
        .projectGetRegions: SemanticOracleFixture(
            response: """
                {"regions":[{"name":"Audio 1","trackIndex":0,"startBar":1,"endBar":5,\
                "kind":"audio","rawHelp":null}],"complete":false,\
                "scope":"visible_arrange_area","reason":"logic_ax_viewport_only",\
                "returned_count":1,"_debug":{"layoutItems":1,"nonRegion":0}}
                """,
            readback: "{\"cache_age_sec\":1.0,\"fetched_at\":null,\"ax_occluded\":false,"
                + "\"source\":\"ax_live\",\"data\":[]}",
            customMutants: [
                .init(.malformed, "not json"),
                .init(.malformed, "{}"),
                // The contradiction a flat enum over both scopes would have let through: a read
                // claiming it covered everything while naming the viewport-limited scope.
                .init(
                    .wellFormedButWrong,
                    "{\"complete\":true,\"scope\":\"visible_arrange_area\",\"regions\":[],\"returned_count\":0}"
                ),
                // The mirror: limited, but naming the whole-arrangement scope.
                .init(
                    .wellFormedButWrong,
                    "{\"complete\":false,\"scope\":\"whole_arrangement\",\"regions\":[],\"returned_count\":0,"
                        + "\"reason\":\"logic_ax_viewport_only\"}"
                ),
                // Limited, correct scope, but declining to say WHY it is limited.
                .init(
                    .wellFormedButWrong,
                    "{\"complete\":false,\"scope\":\"visible_arrange_area\",\"regions\":[],\"returned_count\":0}"
                ),
                // A reader that advertises three and ships one. The constraint list this oracle
                // replaced could not express this at all, in either branch.
                .init(
                    .wellFormedButWrong,
                    "{\"complete\":true,\"scope\":\"whole_arrangement\",\"returned_count\":3,"
                        + "\"regions\":[{\"name\":\"Audio 1\"}]}"
                ),
                // `complete` stringified -- NSNumber/String confusion must not pass.
                .init(
                    .wellFormedButWrong,
                    "{\"complete\":\"true\",\"scope\":\"whole_arrangement\",\"regions\":[],\"returned_count\":0}"
                ),
                // A review's counterexample: on Darwin a JSON boolean is a CFBoolean-backed
                // NSNumber, so `as? Int` bridged this to 0 and it agreed with an empty array.
                // The constraint list this closure replaced rejected it.
                .init(
                    .wellFormedButWrong,
                    "{\"complete\":false,\"scope\":\"visible_arrange_area\","
                        + "\"reason\":\"logic_ax_viewport_only\",\"regions\":[],\"returned_count\":false}"
                ),
                // Complete, yet naming a limitation it also claims not to have.
                .init(
                    .wellFormedButWrong,
                    "{\"complete\":true,\"scope\":\"whole_arrangement\",\"regions\":[],"
                        + "\"returned_count\":0,\"reason\":\"bogus_limitation\"}"
                ),
                // "is an array" was the whole of the old check; nulls are not regions.
                .init(
                    .wellFormedButWrong,
                    "{\"complete\":true,\"scope\":\"whole_arrangement\",\"regions\":[null],"
                        + "\"returned_count\":1}"
                ),
            ]
        ),
        .projectExportPlan: SemanticOracleFixture(
            response: """
                {"schema":"logic_pro_mcp_export_manifest.v1","run_id":"run-1",\
                "generated_at":"1970-01-01T00:00:00Z","status":"planned",\
                "execution_mode":"dry_run_only","output_root":"/tmp/exports",\
                "collision_policy":"suffix","naming_policy":"project_name",\
                "project_count":1,"projects":[{"path":"/tmp/a.logicx"}],\
                "required_confirmations":[],"unsupported_or_blocked_steps":[],\
                "baseline_verification":[],"enhancement_path":[],\
                "next_safe_action":"execute_export_run"}
                """,
            readback: "{\"cache_age_sec\":null,\"fetched_at\":null,\"ax_occluded\":false,"
                + "\"source\":\"default\",\"data\":{\"name\":\"Untitled\",\"trackCount\":0}}"
        ),
        .projectAudit: SemanticOracleFixture(
            response: """
                {"schema":"logic_pro_mcp_project_audit.v1","status":"ok",\
                "generated_at":"1970-01-01T00:00:00Z","read_only":true,\
                "project":{"name":"Untitled","sample_rate":48000,"tempo":120,\
                "time_signature":"4/4","track_count":3,"provenance":"ax_live"},\
                "evidence":{"has_document":true,"ax_occluded":false},\
                "findings":[],"cleanup_plan":[]}
                """,
            readback: """
                {"schema":"logic_pro_mcp_project_audit.v1","status":"ok",\
                "generated_at":"1970-01-01T00:00:00Z","read_only":true,\
                "project":{"name":"Untitled","sample_rate":48000,"tempo":120,\
                "time_signature":"4/4","track_count":3,"provenance":"ax_live"},\
                "evidence":{"has_document":true,"ax_occluded":false},\
                "findings":[],"cleanup_plan":[]}
                """
        ),
        // #965: the cache-only population report on a cold cache. Nothing was
        // read yet, so every domain is `unavailable` with a named reason and
        // `overall.complete` is false — the honest shape, not a green one.
        // Mock draft shape only; this fixture is not an observation or mutation receipt.
        .projectPlanSessionRepair: SemanticOracleFixture(
            response: """
                {"schema":"logic_pro_mcp_session_repair_plan.v2","read_only":true,
                "requires_plan_confirmation":true,"executable":false}
                """,
            readback: "{}"
        ),
        // #1688: mock dry-run organize plan shape; not an observation.
        .projectOrganizePlan: SemanticOracleFixture(
            response: """
                {"schema":"logic_pro_mcp_organize_plan.v1","execution_mode":"dry_run_only",
                "write_attempted":false,"unclassified_count":0,"steps":[]}
                """,
            readback: "{}"
        ),
        .projectInspectSession: SemanticOracleFixture(
            response: """
                {"schema":"logic_pro_mcp_session_population.v1","read_only":true,\
                "snapshot_id":"snap_0_t0_m0_p0","scope":"whole_project",\
                "requested_domains":["tracks","strips","associations","hierarchy"],\
                "project":{"status":"references_disabled","name":"","project_epoch":0},\
                "capture":{"began_at":"1970-01-01T00:00:00.000Z","ended_at":"1970-01-01T00:00:00.000Z"},\
                "sources":{"tracks":"ax_poll_cache","strips":"mixer_not_visible","expected_count":"project_file"},\
                "tracks":{"coverage":"unavailable","reasons":["no_live_track_read_yet"],\
                "witnesses":{"first_row":null,"last_row":null,"count":0},"rows":[],\
                "ambiguous_track_indices":[],"collapsed_stack_rows":[]},\
                "strips":{"coverage":"unavailable","reasons":["mixer_not_visible"],"witnesses":{"count":0},"rows":[]},\
                "associations":{"coverage":"unavailable","reasons":["no_observed_association_evidence"]},\
                "hierarchy":{"coverage":"unavailable","reasons":["parent_depth_not_observed"]},\
                "overall":{"complete":false,"incomplete_domains":["tracks","strips","associations","hierarchy"]},\
                "ui_effects":{"navigation_performed":false,"restoration":"not_applicable"}}
                """,
            readback: """
                {"schema":"logic_pro_mcp_session_population.v1","read_only":true,\
                "snapshot_id":"snap_0_t0_m0_p0","scope":"whole_project",\
                "requested_domains":["tracks","strips","associations","hierarchy"],\
                "project":{"status":"references_disabled","name":"","project_epoch":0},\
                "capture":{"began_at":"1970-01-01T00:00:00.000Z","ended_at":"1970-01-01T00:00:00.000Z"},\
                "sources":{"tracks":"ax_poll_cache","strips":"mixer_not_visible","expected_count":"project_file"},\
                "tracks":{"coverage":"unavailable","reasons":["no_live_track_read_yet"],\
                "witnesses":{"first_row":null,"last_row":null,"count":0},"rows":[],\
                "ambiguous_track_indices":[],"collapsed_stack_rows":[]},\
                "strips":{"coverage":"unavailable","reasons":["mixer_not_visible"],"witnesses":{"count":0},"rows":[]},\
                "associations":{"coverage":"unavailable","reasons":["no_observed_association_evidence"]},\
                "hierarchy":{"coverage":"unavailable","reasons":["parent_depth_not_observed"]},\
                "overall":{"complete":false,"incomplete_domains":["tracks","strips","associations","hierarchy"]},\
                "ui_effects":{"navigation_performed":false,"restoration":"not_applicable"}}
                """
        ),
        .projectCleanupPlan: SemanticOracleFixture(
            response: """
                {"schema":"logic_pro_mcp_project_cleanup_plan.v1",\
                "source_audit_schema":"logic_pro_mcp_project_audit.v1","status":"ok",\
                "generated_at":"1970-01-01T00:00:00Z","read_only":true,\
                "requires_plan_confirmation":true,"steps":[]}
                """,
            readback: """
                {"schema":"logic_pro_mcp_project_cleanup_plan.v1",\
                "source_audit_schema":"logic_pro_mcp_project_audit.v1","status":"ok",\
                "generated_at":"1970-01-01T00:00:00Z","read_only":true,\
                "requires_plan_confirmation":true,"steps":[]}
                """
        ),
        // A successful analysis of a real bounce. NOT the empty-params probe
        // body: that one is `verification.status:"fail"`, and AudioDispatcher
        // sets `isError: status == .fail`, so a fail body can never reach this
        // oracle with isError:false. Pairing a fail body with a qualifying
        // (isError:false) drive would have modelled a state the handler cannot
        // produce — the fixture now models the success the oracle exists to pin.
        .audioAnalyzeFile: SemanticOracleFixture(
            response: """
                {"schema":"logic_pro_mcp_audio_analysis.v1",\
                "path":"/Users/qualification/bounce.wav","exists":true,\
                "format":"wav","duration_seconds":8.0,"sample_rate":48000,\
                "channel_count":1,"frame_count":384000,"file_size_bytes":768044,\
                "rms_dbfs":-11.63,"peak_dbfs":-7.27,"true_peak_dbfs":-6.02,\
                "loudness_estimate_lufs":-11.63,"loudness_method":"rms_estimate",\
                "loudness":{"integrated_lufs":-8.32,"loudness_range_lu":10,"true_peak_dbtp":-6.02},\
                "silence_ratio":0.02,"non_silent_duration_seconds":7.84,\
                "spectral_centroid_hz":8000.0,\
                "frequency_peaks":[{"frequencyHz":8000.0,"magnitude":0.8}],\
                "verification":{"status":"pass","reasons":[]}}
            """,
            readback: #"{"file_size_bytes":768044,"frame_count":384000}"#
        ),
        .audioAnalyzeSpectrum: SemanticOracleFixture(
            response: """
                {"analysisRef":"audio.analyze_spectrum",\
                "artifactFingerprint":"not_computed_by_dispatcher",\
                "sampleRate":48000,"channelCount":2,"durationSeconds":12.5,\
                "windowsAnalyzed":64,"channelMode":"stereo_energy_average",\
                "complete":true,"bands":[{"centerHz":20.0,"energyDb":-72.0}],\
                "resonances":[{"hz":5001.953125,"gainDb":36.0,"q":8.6,\
                "resolutionLimited":true}],"spectralCentroidHz":2200.0,\
                "frequencyPeaks":[{"frequency_hz":5001.953125,"magnitude":0.5}],\
                "classification":"fullMix","levelConfidence":0.8}
                """,
            readback: health
        ),
        .audioRecommendEQ: SemanticOracleFixture(
            response: """
                {"bands":[{"centerHz":5001.953125,"gainDb":-36.0,"q":8.6,\
                "reason":"resonance_cut"}]}
                """,
            readback: health,
            customMutants: [
                .init(.malformed, "not json"),
                .init(.malformed, "{}"),
                // An empty band list is the REFUSAL branch, and a refusal that will not say why
                // is not a safe refusal -- it is an unexplained one.
                .init(.wellFormedButWrong, "{\"bands\":[]}"),
                // Declining for a reason the engine cannot produce.
                .init(.wellFormedButWrong, "{\"bands\":[],\"reason\":\"because_i_said_so\"}"),
                // Recommending AND claiming it could not recommend.
                .init(
                    .wellFormedButWrong,
                    "{\"bands\":[{\"centerHz\":5000,\"gainDb\":-36.0,\"q\":8.6,"
                        + "\"reason\":\"resonance_cut\"}],\"reason\":\"level_below_minimum\"}"
                ),
                // A cut outside the audible range the old constraint pinned.
                .init(
                    .wellFormedButWrong,
                    "{\"bands\":[{\"centerHz\":19,\"gainDb\":-36.0,\"q\":8.6,\"reason\":\"resonance_cut\"}]}"
                ),
                // A band that is not a resonance cut.
                .init(
                    .wellFormedButWrong,
                    "{\"bands\":[{\"centerHz\":5000,\"gainDb\":-36.0,\"q\":8.6,\"reason\":\"guesswork\"}]}"
                ),
                // CFBoolean where a number belongs -- the hole a review found in get_regions.
                .init(
                    .wellFormedButWrong,
                    "{\"bands\":[{\"centerHz\":false,\"gainDb\":-36.0,\"q\":8.6,\"reason\":\"resonance_cut\"}]}"
                ),
                // A scalar where a band object belongs.
                .init(.wellFormedButWrong, "{\"bands\":[5000]}"),
            ]
        ),
        .mixerGetOutputVerified: SemanticOracleFixture(
            response: """
                {"state":"A","success":true,"verified":true,"operation":"mixer.get_output_verified",\
                "write_attempted":false,"snapshot_atomic":false,"verify_source":"ax_output_menu_checkmark",\
                "menu_custody_at_read":true,"source_custody_after_cleanup":true,\
                "output_checkmark_reads_observed":2,"output_checkmark_reads_agree":true,\
                "current_output":{"kind":"stereo_output"}}
                """,
            readback: "{}"
        ),
        .mixerGetInputBusVerified: SemanticOracleFixture(
            response: """
                {"state":"A","success":true,"verified":true,"operation":"mixer.get_input_bus_verified",\
                "write_attempted":false,"snapshot_atomic":false,"verify_source":"ax_input_menu_checkmark",\
                "menu_custody_at_read":true,"source_custody_after_cleanup":true,\
                "output_checkmark_reads_observed":2,"output_checkmark_reads_agree":true,\
                "input_scope":"bus_only","current_input":{"kind":"bus","number":256}}
                """,
            readback: "{}"
        ),
        .mixerGetSendDestinationVerified: SemanticOracleFixture(
            response: """
                {"state":"A","success":true,"verified":true,"operation":"mixer.get_send_destination_verified",\
                "write_attempted":false,"snapshot_atomic":false,"verify_source":"ax_send_menu_checkmark",\
                "menu_custody_at_read":true,"source_custody_after_cleanup":true,\
                "output_checkmark_reads_observed":2,"output_checkmark_reads_agree":true,\
                "send_ordinal":1,"current_destination":{"kind":"bus","number":1}}
                """,
            readback: "{}"
        ),
        .mixerGetSendBypassVerified: SemanticOracleFixture(
            response: """
                {"state":"A","success":true,"verified":true,"operation":"mixer.get_send_bypass_verified",\
                "write_attempted":false,"snapshot_atomic":false,"verify_source":"ax_owned_send_checkbox",\
                "send_ordinal":0,"before":false,"bypassed":false,\
                "checked_destination":{"kind":"stereo_output"},\
                "protected_nonrouting_titles":["Post Fader"],"ax_action_names":["AXPress"],"ax_action_names_status":0}
                """,
            // No independent typed bypass field is supplied by the resource.
            readback: "{}"
        ),
        .midiListPorts: SemanticOracleFixture(
            response: """
                {"sources":["IAC Driver Bus 1","Logic Pro Virtual In"],\
                "destinations":["IAC Driver Bus 1"]}
                """,
            readback: """
                {"sources":["IAC Driver Bus 1","Logic Pro Virtual In"],\
                "destinations":["IAC Driver Bus 1"]}
                """,
            customMutants: [
                .init(.malformed, "not json"),
                // Well-formed JSON object, but the contract's keys are absent.
                .init(.wellFormedButWrong, "{\"destinations\":[\"IAC Driver Bus 1\"]}"),
                .init(.wellFormedButWrong, "{\"ports\":[\"IAC Driver Bus 1\"]}"),
                // A truncated port list — the exact damage this echo check
                // exists to catch.
                .init(
                    .readbackDivergence,
                    "{\"sources\":[\"IAC Driver Bus 1\"],\"destinations\":[\"IAC Driver Bus 1\"]}"
                ),
                // Ordering is part of the identity: the resource serves the same
                // handler's bytes, so a reorder means something transformed them.
                .init(
                    .readbackDivergence,
                    "{\"sources\":[\"Logic Pro Virtual In\",\"IAC Driver Bus 1\"],"
                        + "\"destinations\":[\"IAC Driver Bus 1\"]}"
                ),
                // Response is fine; the readback is a degraded resource body.
                .init(
                    .readbackDivergence,
                    """
                    {"sources":["IAC Driver Bus 1","Logic Pro Virtual In"],\
                    "destinations":["IAC Driver Bus 1"]}
                    """,
                    readbackOverride: "{\"error\":\"CoreMIDI client not initialized\"}"
                ),
            ]
        ),
        .midiReadRegionEvents: {
            let body = """
            {"state":"B","success":true,"verified":false,"reason":"timing_and_traversal_unproven",
            "scope":"selected_region_event_list_observation","region_ref_scope":"session_project",
            "region_ref":"rgn_00000000-0000-0000-0000-000000000001",
            "selected_region_observation":{"name":"Take","track_index":2,"start_bar":1,"end_bar":2,"kind":"midi"},
            "raw_rows":[],"live_header_titles":["L","M","Position","Status","Ch","Num","Val","Length/Info"],
            "event_list_item_count_text":"0 Events","event_list_region_path":"Take",
            "observed_rows_content_stable":true,"event_list_owner_proven":true,"canonical_notes_complete":false,
            "row_selection_write_attempted":false,"row_selection_restored":true,"write_attempted":false}
            """
            return SemanticOracleFixture(response: body, readback: "{}", customMutants: [
                .init(.malformed, "{}"),
                .init(.wellFormedButWrong, body.replacingOccurrences(of: "session_project", with: "observation_only")),
                .init(.wellFormedButWrong, body.replacingOccurrences(of: "rgn_", with: "trk_"))
            ])
        }(),
        .midiReadSelectedRegionEvents: {
            let stabilityToken = ",\"observed_rows_content_stable\":true"
            let response = """
                {"state":"B","success":true,"verified":false,\
                "reason":"identity_timing_and_traversal_unproven",\
                "scope":"selected_region_and_unbound_event_list_observation",\
                "selected_region_observation":{"name":"Selected MIDI","track_index":3,\
                "start_bar":9,"end_bar":12,"kind":"midi"},\
                "raw_rows":[{"L":{},"M":{},"Position":{"group_slider_values":[9,1,1,1]},\
                "Status":{"value_description":"Note"},"Ch":{"slider_value":1},\
                "Num":{"slider_value":60},"Val":{"value_description":"100"},\
                "Length/Info":{"group_slider_values":[0,1,0,0]}}],\
                "live_header_titles":["L","M","Position","Status","Ch","Num","Val","Length/Info"],\
                "event_list_item_count_text":"1 Event","event_list_region_path":"Selected MIDI",\
                "observed_rows_content_stable":true,\
                "event_list_owner_proven":false,"canonical_notes_complete":false,\
                "row_selection_write_attempted":false,"row_selection_restored":true,"write_attempted":false}
                """
            return SemanticOracleFixture(
                response: response,
                readback: "{}",
                customMutants: [
                .init(
                    .wellFormedButWrong,
                    response.replacingOccurrences(of: stabilityToken, with: "")
                ),
                .init(
                    .wellFormedButWrong,
                    response.replacingOccurrences(
                        of: stabilityToken,
                        with: ",\"observed_rows_content_stable\":false"
                    )
                ),
                .init(.malformed, "{}"),
                .init(
                    .wellFormedButWrong,
                    "{\"state\":\"B\",\"success\":true,\"verified\":true,"
                        + "\"reason\":\"identity_timing_and_traversal_unproven\","
                        + "\"scope\":\"selected_region_and_unbound_event_list_observation\"}"
                ),
                .init(
                    .wellFormedButWrong,
                    response.replacingOccurrences(
                        of: "\"start_bar\":9,\"end_bar\":12",
                        with: "\"start_bar\":12,\"end_bar\":9"
                    )
                ),
                .init(
                    .wellFormedButWrong,
                    response.replacingOccurrences(
                        of: "\"Num\":{\"slider_value\":60}",
                        with: "\"Num\":{\"slider_value\":true}"
                    )
                ),
                .init(
                    .wellFormedButWrong,
                    response.replacingOccurrences(
                        of: "\"Num\":{\"slider_value\":60}",
                        with: "\"Num\":{}"
                    )
                ),
                ]
            )
        }(),
        .tracksListLibrary: SemanticOracleFixture(
            response: """
                {"categories":["Bass","Drum Kit"],\
                "presetsByCategory":{"Bass":["Deep Sub"]},\
                "currentCategory":"Bass","currentPreset":"Deep Sub"}
                """,
            readback: """
                {"categories":["Bass","Drum Kit"],\
                "presetsByCategory":{"Bass":["Deep Sub"]},\
                "currentCategory":"Bass","currentPreset":"Deep Sub"}
                """,
            customMutants: [
                .init(.malformed, "not json"),
                // The selected category must own the only immediate preset list.
                .init(
                    .wellFormedButWrong,
                    "{\"categories\":[\"Bass\",\"Ghost\"],\"presetsByCategory\":"
                        + "{\"Ghost\":[\"Deep Sub\"]},\"currentCategory\":\"Bass\"}"
                ),
                // presetsByCategory carries the key, but not a preset LIST.
                .init(
                    .wellFormedButWrong,
                    "{\"categories\":[\"Bass\"],\"presetsByCategory\":"
                        + "{\"Bass\":\"Deep Sub\"},\"currentCategory\":\"Bass\"}"
                ),
                // Vacuous: an empty inventory agrees with itself but verifies nothing.
                .init(
                    .wellFormedButWrong,
                    "{\"categories\":[],\"presetsByCategory\":{}}",
                    readbackOverride: "{\"categories\":[],\"presetsByCategory\":{}}"
                ),
                .init(.wellFormedButWrong, "{\"categories\":[\"Bass\",\"Drum Kit\"]}"),
                // Both shapes are individually valid but disagree.
                .init(
                    .readbackDivergence,
                    "{\"categories\":[\"Bass\"],\"presetsByCategory\":"
                        + "{\"Bass\":[\"Deep Sub\"]},\"currentCategory\":\"Bass\"}"
                ),
                // Explicit host unavailability must fail closed.
                .init(
                    .readbackDivergence,
                    """
                    {"categories":["Bass","Drum Kit"],\
                    "presetsByCategory":{"Bass":["Deep Sub"]},\
                    "currentCategory":"Bass","currentPreset":"Deep Sub"}
                    """,
                    readbackOverride: "{\"available\":false,"
                        + "\"reason\":\"explicit_library_panel_unavailable\"}"
                ),
            ]
        ),
        .tracksScanLibrary: SemanticOracleFixture(
            response: """
                {"source":"disk","root":{"generatedAt":"1970-01-01T00:00:00Z",\
                "scanDurationMs":42,"measuredSettleDelayMs":0,"selectionRestored":true,\
                "truncatedBranches":0,"probeTimeouts":0,"cycleCount":0,"nodeCount":3,\
                "leafCount":2,"folderCount":1,"candidatePatchCount":2,\
                "nonApplicablePatchCount":0,"root":{"name":"Library","path":"/",\
                "kind":"folder","children":[]},"categories":["Bass"],\
                "presetsByCategory":{"Bass":["Deep Sub"]},"skippedDirectoryCount":0,\
                "scanWarnings":[]}}
                """,
            readback: """
                {"cache_age_sec":12.0,"fetched_at":"1970-01-01T00:00:00Z",\
                "ax_occluded":false,"data":{"categories":["Bass"],"source":"ax"}}
                """
        ),
        .tracksResolvePath: SemanticOracleFixture(
            response: """
                {"exists":true,"kind":"leaf","matchedPath":"Bass/Deep Sub",\
                "source":"disk","loadable":true}
                """,
            readback: """
                {"cache_age_sec":12.0,"fetched_at":"1970-01-01T00:00:00Z",\
                "ax_occluded":false,"data":{"categories":["Bass"],"source":"ax"}}
                """,
            customMutants: [
                .init(.malformed, "not json"),
                .init(.malformed, "{}"),
                // A hit that cannot say what it matched.
                .init(.wellFormedButWrong, "{\"exists\":true,\"kind\":\"leaf\"}"),
                // A hit that cannot classify the node it found.
                .init(.wellFormedButWrong, "{\"exists\":true,\"matchedPath\":\"Bass/Deep Sub\"}"),
                // A hit classified outside LibraryNodeKind.
                .init(
                    .wellFormedButWrong,
                    "{\"exists\":true,\"kind\":\"mystery\",\"matchedPath\":\"Bass/Deep Sub\"}"
                ),
                // A bare miss with no explanation.
                .init(.wellFormedButWrong, "{\"exists\":false}"),
                // `exists` stringified — NSNumber/String confusion must not pass.
                .init(
                    .wellFormedButWrong,
                    "{\"exists\":\"true\",\"kind\":\"leaf\",\"matchedPath\":\"Bass/Deep Sub\"}"
                ),
            ]
        ),
        .tracksScanPluginPresets: SemanticOracleFixture(
            response: """
                {"schemaVersion":1,"pluginName":"(focused-plugin)",\
                "pluginIdentifier":"(unknown — T6 will resolve via AU registry)",\
                "contentHash":"(deferred)","generatedAt":"1970-01-01T00:00:00Z",\
                "scanDurationMs":18,"measuredSubmenuOpenDelayMs":250,\
                "truncatedBranches":0,"probeTimeouts":0,"cycleCount":0,\
                "nodeCount":2,"leafCount":1,"folderCount":1,\
                "root":{"name":"Setting","path":"","kind":"folder","children":[]}}
                """,
            readback: """
                {"cache_age_sec":12.0,"fetched_at":"1970-01-01T00:00:00Z",\
                "ax_occluded":false,"data":{"categories":["Bass"],"source":"ax"}}
                """
        ),

        // ── #373 Phase B1 — verified-write State-A fixtures ──────────────────
        // Each is a faithful State-A payload from the op's `encodeStateA` /
        // `encodeV2StateA` path. `observed` is the DETENT/TOLERANCE-quantized
        // read-back where the handler quantizes (mixer sliders, set_param_verified)
        // — deliberately ≠ `requested` — so the fixtures model the real verified
        // shape, not an idealized requested==observed. Readback is unused (no
        // oracle here cross-checks), so it is a bare `{}`.

        // AccessibilityChannel+Mixer.moveSlider: `level_db` is Logic's text after the last move.
        .mixerSetVolume: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A",\
                "operation":"mixer.set_volume","track":0,"control":"volume",\
                "requested":"-6.0","target_identity":{"track_index":0,"control":"volume"},\
                "level_db_before":"0.0","level_db":"-6.0","observed_raw":113.0,"changed":true,\
                "verify_source":"ax_slider","write_method":"ax_increment_decrement","write_attempted":true}
                """,
            readback: "{}"
        ),
        // The same for a pan knob: -0.30 is nearest to step -19 of -64...63, raw 45 on a track header.
        .mixerSetPan: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A",\
                "operation":"mixer.set_pan","track":1,"control":"pan",\
                "requested":-0.30,"target_identity":{"track_index":1,"control":"pan"},\
                "observed_before":0.0,"observed":-0.296875,"observed_raw":45.0,"target_raw":45.0,"changed":true,\
                "verify_source":"ax_slider","write_method":"ax_increment_decrement","write_attempted":true}
                """,
            readback: "{}"
        ),
        .mixerSetMasterVolume: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A",\
                "operation":"mixer.set_master_volume","control":"volume","strip":"Master",\
                "requested":"-6.0","level_db_before":"0.0","level_db":"-6.0","changed":true,\
                "verify_source":"ax_slider","write_attempted":true}
                """,
            readback: "{}"
        ),
        // AccessibilityChannel+Tracks.defaultSelectTrack: requested==selected==observed.
        .tracksSelect: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A",\
                "requested":2,"selected":2,"observed":2}
                """,
            readback: "{}"
        ),
        // AccessibilityChannel+Tracks.defaultRenameTrack: observed name == requested.
        .tracksRename: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","track":2,\
                "requested":"Lead Synth","observed":"Lead Synth","via":"ax_set_value"}
                """,
            readback: "{}"
        ),
        .tracksSetColorVerified: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","source":"saved_project","saved":true,
                 "color":73,"observed_color":73,"expected_before":81,"target_ref":"trk_target","strip":"Audio 1"}
                """,
            readback: "{}"
        ),
        // #448 AccessibilityChannel+Tracks.defaultSortTracks: State A contains
        // the complete independently re-read order, exactly matching expected.
        .tracksSortVerified: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A",\
                "operation":"track.sort_verified","criterion":"track_name",\
                "actuated_criterion":"track_name","actuated_menu_item_label":"트랙 이름",\
                "expected_order":["trk_bass","trk_kick"],"before_order":["trk_kick","trk_bass"],\
                "after_order":["trk_bass","trk_kick"],"before_track_count":2,"after_track_count":2}
                """,
            readback: "{}"
        ),
        // AccessibilityChannel+Tracks.defaultSetTrackToggle (Mute): requested==observed bool.
        // Mute's coordinate-free primary is exclusive-select + key 'm' (#106).
        .tracksMute: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","track":1,\
                "button":"Mute","requested":true,"verification_source":"ax_value",\
                "observed":true,"action":"keyboard-mute"}
                """,
            readback: "{}"
        ),
        .tracksSolo: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","track":1,\
                "button":"Solo","requested":true,"verification_source":"ax_value",\
                "observed":true,"action":"keyboard-solo"}
                """,
            readback: "{}"
        ),
        // Arm's coordinate-free path is exclusive-select + a user-assigned
        // "Toggle Track Record Enable" key command (#106; 'r' is transport Record).
        .tracksArm: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","track":1,\
                "button":"Record","requested":true,"verification_source":"ax_value",\
                "observed":true,"action":"keyboard-arm"}
                """,
            readback: "{}"
        ),
        .tracksSetInputMonitoring: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","track":1,\
                "button":"Input Monitoring","requested":true,"verification_source":"same_checkbox_reread",\
                "observed":true,"action":"press","other_tracks_changed":[]}
                """,
            readback: "{}"
        ),
        // TrackDispatcher.arm_only: armed==target_track, requested_enabled==observed_enabled.
        .tracksArmOnly: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A",\
                "operation":"track.arm_only","armed":2,"target_track":2,\
                "armedSuccess":true,"requested_enabled":true,"observed_enabled":true,\
                "verification_source":"ax_value","disarmed":[0,1],\
                "unverifiedDisarm":[],"failedDisarm":[],"detail":"track 2 armed"}
                """,
            readback: "{}"
        ),
        // MCUChannel.executeAutomation (fast path): mode == observed_mode.
        .tracksSetAutomation: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A",\
                "function":"set_automation","track":1,"mode":"read",\
                "observed_mode":"read","write_attempted":false}
                """,
            readback: "{}"
        ),
        // AccessibilityChannel+PatchBrowser.setTrackInstrument: the track shows the requested patch.
        .tracksSetInstrument: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A",\
                "operation":"track.set_instrument","requested_path":"Bass/Deep Sub",\
                "requested_patch_name":"Deep Sub","track":1,"track_name":"Bass",\
                "write_attempted":true,"select_returned":true,"via":"browser_row",\
                "observed_patch_name":"Deep Sub","observed_track_name":"Deep Sub",\
                "verify_source":"track_name","browser_restored":true}
                """,
            readback: "{}"
        ),
        // AccessibilityChannel+VerifiedPlugins.defaultSetParamVerified (HC v2):
        // hc_schema 2, same-surface write/verify. Compressor Threshold — a real
        // catalog param whose unit is 0..100 (normalized %) with tolerance 1.0, so
        // observed_normalized 60.5 is within the payload's OWN tolerance of the
        // requested 60.0 (|0.5| ≤ 1.0) — exercising the data-driven `.field` bound.
        .pluginsSetParamVerified: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","hc_schema":2,\
                "operation":"logic_plugins.set_param_verified",\
                "target_identity":{"track":0,"insert":0,"plugin_id":"logic.stock.compressor"},\
                "param":"threshold","requested_normalized":60.0,"observed_normalized":60.5,\
                "observed_display":"60.5 %","display_unit":"%","tolerance":1.0,\
                "write_source":"ax_plugin_window","verify_source":"ax_plugin_window"}
                """,
            readback: "{}"
        ),

        // ── #373 Phase B2 — transport + navigate verified State-A fixtures ────
        // Each is a faithful State-A payload from the op's dispatcher/channel
        // `encodeStateA` path. Readback is unused (no B2 oracle cross-checks), so
        // it is a bare `{}`.

        // TransportDispatcher.handleVerifiedTransportCommand(.play) write path:
        // observed_after summary shows isPlaying:true (the State-A gate).
        .transportPlay: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A",\
                "operation":"transport.play","verify_source":"transport_state",\
                "write_attempted":true,"poll_attempts":1,\
                "observed_before":{"isPlaying":false,"isRecording":false,\
                "position":"1.1.1.1","tempo":120},\
                "observed_after":{"isPlaying":true,"isRecording":false,\
                "position":"1.3.1.1","tempo":120},"write_result":{"state":"B"}}
                """,
            readback: "{}"
        ),
        // .record gate: observed_after shows isPlaying && isRecording.
        .transportRecord: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A",\
                "operation":"transport.record","verify_source":"transport_state",\
                "write_attempted":true,"poll_attempts":1,\
                "observed_before":{"isPlaying":false,"isRecording":false,\
                "position":"1.1.1.1","tempo":120},\
                "observed_after":{"isPlaying":true,"isRecording":true,\
                "position":"1.2.1.1","tempo":120},"write_result":{"state":"B"}}
                """,
            readback: "{}"
        ),
        // verifiedStopResult post-write path (stopObservedExtras): FLAT observed_*
        // keys, verify_source ax_transport_state.
        .transportStop: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A",\
                "operation":"transport.stop","requested_state":"stopped",\
                "verify_source":"ax_transport_state","write_attempted":true,\
                "poll_attempts":2,"observed_isPlaying":false,"observed_isRecording":false,\
                "observed_position":"5.1.1.1","observed_time_position":"00:00:08:12",\
                "write_result":{"state":"B"}}
                """,
            readback: "{}"
        ),
        // verifiedPauseResult post-write path: verify_source transport_state; paused reads as
        // Play still on with the playhead still.
        .transportPause: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A",\
                "operation":"transport.pause","requested_state":"paused",\
                "verify_source":"transport_state","write_attempted":true,\
                "stillness_gap_ms":1000,"observed_isPlaying":true,\
                "observed_position":"5.1","write_result":{"state":"B"}}
                """,
            readback: "{}"
        ),
        // clickControlBarCheckbox(Cycle): observed:true == !previous:false.
        .transportToggleCycle: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","button":"Cycle",\
                "control":"Cycle","observed":true,"previous":false,\
                "action":"axpress","attempts":["axpress"]}
                """,
            readback: "{}"
        ),
        // clickControlBarCheckbox(Count In).
        .transportToggleCountIn: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","button":"Count In",\
                "control":"Count In","observed":true,"previous":false,\
                "action":"axpress","attempts":["axpress"]}
                """,
            readback: "{}"
        ),
        // defaultToggleAutopunch: observed:true == !previous:false, action axpress.
        .transportToggleAutopunch: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","button":"Autopunch",\
                "control":"Autopunch","operation":"transport.toggle_autopunch",\
                "action":"axpress","previous":false,"observed":true,"requested":true}
                """,
            readback: "{}"
        ),
        // toggle_metronome — AX-verified shape (clickControlBarCheckbox). The
        // oracle pins only the channel-independent envelope (the two channel shapes
        // share no non-envelope key); the dispatcher-verified keycmd shape and the
        // no-op/failure rejection are covered by a dedicated engine test.
        .transportToggleMetronome: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","button":"Metronome",\
                "control":"메트로놈 클릭","observed":true,"previous":false,\
                "action":"axpress","attempts":["axpress"]}
                """,
            readback: "{}"
        ),
        // defaultSetTempo: observed is the control bar's own reading of the requested tempo.
        .transportSetTempo: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A",\
                "requested":120.0,"observed":120.0,"via":"slider-increment"}
                """,
            readback: "{}"
        ),
        // finalizeGotoPositionResult: observed position == requested (exact landing).
        .transportGotoPosition: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A",\
                "verification_source":"transport_state","requested":"5.1.1.1",\
                "observed":"5.1.1.1","observed_time_position":"00:00:08:12","via":"dialog"}
                """,
            readback: "{}"
        ),
        // navigate.goto_bar → same finalizeGotoPositionResult shape.
        .navigateGotoBar: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A",\
                "verification_source":"transport_state","requested":"9.1.1.1",\
                "observed":"9.1.1.1","observed_time_position":"00:00:14:03","via":"dialog"}
                """,
            readback: "{}"
        ),
        // navigate.goto_marker → canonical marker, same finalize shape.
        .navigateGotoMarker: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A",\
                "verification_source":"transport_state","requested":"12.1.1.1",\
                "observed":"12.1.1.1","observed_time_position":"00:00:22:00","via":"dialog"}
                """,
            readback: "{}"
        ),
        // defaultCaptureMarkers: captured MarkerState rows and observed UI restoration.
        .navigateCaptureMarkers: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A",\
                "operation":"nav.capture_markers","marker_source":"ax_marker_list",\
                "already_open":false,"write_attempted":true,"ui_restored":true,\
                "markers":[{"id":0,"name":"Verse","position":"5.1.1.1",\
                "positionSource":"parser"}]}
                """,
            readback: "{}"
        ),
        // finalizeCreateMarkerResult (named create): observed_marker_name == requested_name,
        // count delta +1.
        .navigateCreateMarker: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A",\
                "operation":"nav.create_marker","method":"accessibility_menu",\
                "menu_path":"Navigate > Create Marker","sent":true,\
                "marker_count_before_channel":2,"marker_count_after_channel":3,\
                "verification_source":"logic://markers","marker_count_before":2,\
                "marker_count_after":3,"requested_name":"Chorus",\
                "observed_marker_id":2,"observed_marker_name":"Chorus",\
                "observed_marker_position":"12.1.1.1","observed_marker_position_source":"parser"}
            """,
            readback: "{}"
        ),
        // defaultDeleteMarker State A: the settled AX marker-list POSITION multiset
        // exactly matched the pre-write positions with the target occurrence
        // removed. Each sorted position entry is length-prefixed, then the entries
        // join without an ambiguous delimiter.
        .navigateToggleView: SemanticOracleFixture(
            response: "{\"state\":\"A\",\"success\":true,\"verified\":true,\"operation\":\"view.set_mixer_visibility\",\"requested_visible\":true,\"before_visible\":false,\"after_visible\":true,\"menu_restored\":true,\"visibility_source\":\"ax_bound_mixer\",\"write_attempted\":true}",
            readback: "{}"
        ),
        .navigateDeleteMarker: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A",\
                "operation":"nav.delete_marker","requested_index":1,\
                "target_name":"Verse","target_position":"5.1.1.1",\
                "prewrite_marker_identities":["5:Intro7:1.1.1.1","5:Verse7:5.1.1.1","6:Chorus8:12.1.1.1"],\
                "target_position_unique":true,"position_evidence_canonical":true,\
                "marker_count_before":3,"write_attempted":true,\
                "readback_settled":true,"marker_count_after":2,\
                "observed_marker_count_before":3,"observed_marker_count_after":2,\
                "expected_survivor_position_multiset":"7:1.1.1.18:12.1.1.1",\
                "observed_survivor_position_multiset":"7:1.1.1.18:12.1.1.1"}
                """,
            readback: """
                {"source":"ax_live","readable":true,"verified_empty":false,
                "position_multiset":"7:1.1.1.18:12.1.1.1","positions_canonical":true,
                "data":[
                  {"id":0,"name":"Intro","position":"1.1.1.1","position_source":"parser","is_canonical":true},
                  {"id":2,"name":"Chorus","position":"12.1.1.1","position_source":"parser","is_canonical":true}
                ]}
                """
        ),
        // defaultRenameMarker post-write path: observed_name == requested_name.
        .navigateRenameMarker: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A",\
                "operation":"nav.rename_marker","index":1,"previous_name":"Verse",\
                "requested_name":"Bridge","observed_name":"Bridge","write_attempted":true}
                """,
            readback: "{}"
        ),
        // defaultSetZoomLevel (level 8 → target 7/9 ≈ 0.7778): observed within 0.02.
        .navigateSetZoom: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","operation":"nav.set_zoom",\
                "axis":"horizontal","level":8,"requested":0.7777777777777778,\
                "observed_before":0.3333333333333333,"observed":0.7777777777777778,\
                "observed_after":0.7777777777777778,"verify_source":"ax_zoom_slider"}
                """,
            readback: "{}"
        ),

        // ── #373 Phase B3 — project/tracks/system/midi verified State-A fixtures ──
        // Each is a faithful payload from the op's verified path (traced to the
        // dispatcher/channel handler). Readback is unused (no B3 oracle
        // cross-checks), so it is a bare `{}`.

        // AccessibilityChannel.saveProject State A: newer file and no unsaved changes.
        .projectSave: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","operation":"project.save",\
                "method":"apple_event","verify_source":"file_mtime","unsaved_changes":false,\
                "document_path":"/Users/qualification/Demo.logicx","observed_mtime":"1970-01-01T00:00:02Z"}
                """,
            readback: "{}"
        ),
        .projectClose: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","operation":"project.close",\
                "method":"apple_event","document_path":"/Users/qualification/Demo.logicx",\
                "unsaved_changes_before":false,"saved":false,"still_open":[]}
                """,
            readback: "{}"
        ),
        .projectQuit: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","operation":"project.quit",\
                "method":"apple_event","process_gone":true}
                """,
            readback: "{}"
        ),
        // save_as: the AX-dialog State-A shape (requested/observed/via). The oracle
        // is envelope-only, so it also accepts the AppleScript shape — proven by
        // `saveAsOracleAcceptsBothChannelShapesYetRejectsUnverified`.
        .projectSaveAs: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A",\
                "requested":"/Users/qualification/Demo.logicx",\
                "observed":"/Users/qualification/Demo.logicx","via":"save-dialog"}
                """,
            readback: "{}"
        ),
        // verifyTrackCreation State A: count increased by 1, type "audio".
        .tracksCreateAudio: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","menu_clicked":"새로운 오디오 트랙",\
                "track_count_before":2,"requested_delta":1,"dialog_confirmation_attempted":false,\
                "type_verified":false,"observed_track_type":"unknown","track_type_verification_source":"observed_header",\
                "verification_source":"track_count_delta","track_count_after":3,"observed_delta":1,\
                "observed_track_index":2,"observed_track_name":"Audio 1",\
                "requested_track_type":"audio"}
                """,
            readback: "{}"
        ),
        // type "software_instrument".
        // #766 — these four carried "audio" / "software_instrument" / "drummer" / "external_midi",
        // and live Logic produces none of them: the header aggregate names more than one type on
        // every track, so the classifier answers `unknown`. A fixture asserting a value the product
        // cannot emit is a passing test about nothing, and it is why the mismatch went unseen —
        // the oracle was only ever run against these, never against a live response.
        .tracksCreateInstrument: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A",\
                "menu_clicked":"새로운 소프트웨어 악기 트랙","track_count_before":2,"requested_delta":1,\
                "dialog_confirmation_attempted":true,"type_verified":false,"observed_track_type":"unknown",\
                "track_type_verification_source":"observed_header",\
                "verification_source":"track_count_delta","track_count_after":3,"observed_delta":1,\
                "observed_track_index":2,"observed_track_name":"Inst 1",\
                "requested_track_type":"software_instrument"}
                """,
            readback: "{}"
        ),
        // type "drummer".
        .tracksCreateDrummer: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A",\
                "menu_clicked":"새로운 Session Player SI 트랙…","track_count_before":2,\
                "requested_delta":1,"dialog_confirmation_attempted":true,\
                "type_verified":false,"observed_track_type":"unknown","track_type_verification_source":"observed_header",\
                "verification_source":"track_count_delta","track_count_after":3,"observed_delta":1,\
                "observed_track_index":2,"observed_track_name":"Drummer","requested_track_type":"drummer"}
                """,
            readback: "{}"
        ),
        // type "external_midi".
        .tracksCreateExternalMIDI: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","menu_clicked":"새로운 외부 MIDI 트랙",\
                "track_count_before":2,"requested_delta":1,"dialog_confirmation_attempted":false,\
                "type_verified":false,"observed_track_type":"unknown","track_type_verification_source":"observed_header",\
                "verification_source":"track_count_delta","track_count_after":3,"observed_delta":1,\
                "observed_track_index":2,"observed_track_name":"External MIDI","requested_track_type":"external_midi"}
                """,
            readback: "{}"
        ),
        // defaultDeleteTrack State A: count decreased by 1 (observed_delta -1).
        .tracksDelete: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","verify_source":"track_names_in_order",\
                "track_count_before":3,"requested_delta":-1,"track_count_after":2,"observed_delta":-1}
                """,
            readback: "{}"
        ),
        // record_sequence verified payload — success+verified WITHOUT state:"A"
        // (hand-assembled via jsonToolTextResult): the region read back on the
        // created track matches the expected bar envelope (start 1, end 3).
        .tracksRecordSequence: SemanticOracleFixture(
            response: """
                {"bar":1,"created_track":3,"recorded_to_track":3,"target_track_index":3,\
                "target_track_name":"Inst 1","note_count":4,"method":"smf_import",\
                "instrument":"not-attempted","expected_start_bar":1,"expected_end_bar":3,\
                "verify_source":"ax_region_delta","region_name":"MIDI Region","start_bar":1,\
                "end_bar":3,"region_kind":"midi","success":true,"verified":true}
                """,
            readback: "{}"
        ),
        // SagaWire.storedOutcome .completed → encodeStateA. saga_state completed.
        .systemSagaExecute: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","journal_scope":"session",\
                "journal_persistence":"cleared_on_server_session_end",\
                "journal_survives_process_restart":false,"idempotency_key":"qual-saga-1",\
                "duplicate":false,"saga_state":"completed",\
                "state_history":["draft","validated","running","completed"],\
                "steps":[{"operation_id":"mixer.set_volume","state":"applied"}]}
                """,
            readback: "{}"
        ),
        // #1906: offline_read and offline_edit receipts (mock shapes, not observations).
        .projectOfflineRead: SemanticOracleFixture(
            response: """
                {"success":true,"path":"/tmp/P.logicx","file_format":2514,"editable_format":true,\
                "write_attempted":false,"project":{"channels":[],"midi_regions":[]}}
                """,
            readback: "{}"
        ),
        .projectTempoMode: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","write_attempted":true,"initial":"keep",
                "requested":"adapt","observed":"adapt","inverse":{"mode":"keep","confirmed":true}}
                """,
            readback: """
                {"initial":"keep","observed":"adapt"}
                """
        ),
        .projectSetTempoEvent: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","write_attempted":true,"initial":120,"requested":119,"observed":119,
                "position":"5 1 1 1 ","inverse":{"path":"/tmp/T.logicx","generation":"g1","confirmed":true,"position":"5 1 1 1 ","bpm":120,"events":[
                {"position":"1 1 1 1 ","tempo":120,"smpte":"01:00:00:00.00"},{"position":"5 1 1 1 ","tempo":119,"smpte":"01:00:08:00.00"}]}}
                """,
            readback: """
                {"path":"/tmp/T.logicx","generation":"g1","position":"5 1 1 1 ","initial":120,"observed":119,
                "after":[{"position":"1 1 1 1 ","tempo":120,"smpte":"01:00:00:00.00"},{"position":"5 1 1 1 ","tempo":119,"smpte":"01:00:08:00.00"}],
                "expected":[{"position":"1 1 1 1 ","tempo":120,"smpte":"01:00:00:00.00"},{"position":"5 1 1 1 ","tempo":119,"smpte":"01:00:08:00.00"}]}
                """
        ),
        .projectOfflineEdit: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","write_attempted":true,"path":"/tmp/E.logicx",\
                "expected":{"pan:Inst 1":"-20"},"rounds":[{"round":1},{"round":2}]}
                """,
            readback: "{}"
        ),
        .projectApplySessionRepair: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","journal_scope":"session",\
                "journal_survives_process_restart":false,"idempotency_key":"approved-view",\
                "plan_id":"retained-plan","digest":"canonical-digest","saga_state":"completed",\
                "state_history":["draft","validated","running","completed"],\
                "steps":[{"operation_id":"navigate.toggle_view","result":{"state":"A","write_boundary_crossed":false},\
                "evidence":{"before_state":{"observed":false},"verification":{"readback":{"observed":false}}}}]}
                """,
            readback: "{}"
        ),
        // saga_cancel .cancelled + verified → encodeStateA. status cancelled.
        .systemSagaCancel: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","journal_scope":"session",\
                "journal_persistence":"cleared_on_server_session_end",\
                "journal_survives_process_restart":false,"idempotency_key":"qual-saga-2",\
                "status":"cancelled","outcome":{"saga_state":"fullyCompensated","verified":true}}
                """,
            readback: "{}"
        ),
        // setup_arm_key .configuredAndVerified → encodeStateA(evidence.extras +
        // chord/command/verified/detail). write_source "gui_assignment".
        .systemSetupArmKey: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","command":"Toggle Track Record Enable",\
                "chord":"⌥⌘R","write_source":"gui_assignment","configuration_write_attempted":true,\
                "verification_mutation_attempted":true,"restored":true,"safe_to_retry":true,\
                "window_opened":true,"search_typed":true,"chord_posted":true,"learn_restored":true,\
                "window_closed":true,"close_confirmed":true,"arm_flip_observed":true,\
                "detail":"Key command assigned via the Key Commands GUI and confirmed by a live record-arm flip."}
                """,
            readback: "{}"
        ),
        // export_support_bundle → encodeStateA({bundle_path, files:[{name,sha256}]}).
        .systemExportSupportBundle: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A",\
                "bundle_path":"/Users/qualification/Library/Logs/LogicProMCP/support-bundles/20260101-000000-demo",\
                "files":[{"name":"doctor.json",\
                "sha256":"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"},\
                {"name":"health.json",\
                "sha256":"5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03"}]}
                """,
            readback: "{}"
        ),
        .midiExportTrackMIDI: nativeTrackMIDI,
        .midiReadTrackNotes: nativeTrackMIDI,
        .midiTransformRegion: SemanticOracleFixture(response: #"{"success":true,"verified":true,"state":"A","phase":"applied","write_attempted":true,"selected_count":1,"after":{"velocity":91},"region_ref":"rgn_fixture","plan_ref":"plan_fixture","after_digest":"fixture"}"#, readback: "{}"),
        // defaultImportMIDIFile State A: track created (delta 1), imported region
        // read back (imported_region_count 1, imported_regions non-empty).
        .midiImportFile: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","requested":"/tmp/logic-pro-mcp/seq.mid",\
                "track_count_before":2,"track_count_after":3,"observed_delta":1,\
                "via":"ax_menu_import","file_open_dialog_seen":true,"tempo_dialog_seen":false,\
                "region_count_before":0,"region_count_after":1,"new_midi_region_count":1,\
                "new_midi_regions":[{"region_name":"seq","track_index":2,"start_bar":1,"end_bar":3,\
                "region_kind":"midi"}],"imported_region_count":1,\
                "imported_regions":[{"region_name":"seq","track_index":2,"start_bar":1,"end_bar":3,\
                "region_kind":"midi"}]}
                """,
            readback: "{}"
        ),
        // mmc_locate bar-path → finalizeGotoPositionResult State A (goto shape).
        .midiMMCLocate: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A",\
                "verification_source":"transport_state","requested":"5.1.1.1",\
                "observed":"5.1.1.1","observed_time_position":"00:00:08:12","via":"dialog"}
                """,
            readback: "{}"
        ),

        // ── #373 Phase B4 — plugin-insert / export / cleanup / edit fixtures ──
        // Each is a faithful payload from the op's verified path (traced to the
        // dispatcher/channel handler). Readback is unused (no B4 oracle
        // cross-checks a separate readback payload), so it is a bare `{}`.

        // AccessibilityChannel+Plugins.defaultInsertPlugin State A: observed slot
        // name matched the requested spec (spec.matches), so verify_source
        // ax_plugin_slot + the readback name are present.
        .mixerInsertPlugin: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","track":0,"slot":1,\
                "plugin_name":"Gain","observed_plugin_name":"Gain",\
                "verify_source":"ax_plugin_slot"}
                """,
            readback: "{}"
        ),
        // AccessibilityChannel+VerifiedPlugins.defaultInsertVerified HC v2 State A:
        // target_identity carries the REQUESTED {track_index,insert,plugin_id};
        // observed_plugin_id/observed_slot are the post-insert readback, gated equal
        // to the request (the RIGHT plugin at the RIGHT slot). plugin_id is the
        // canonical VerifiedPluginCatalog id (logic.stock.effect.gain).
        .pluginsInsertVerified: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","hc_schema":2,\
                "operation":"logic_plugins.insert_verified",\
                "target_identity":{"track_index":0,"insert":1,"plugin_id":"logic.stock.effect.gain"},\
                "observed_plugin_id":"logic.stock.effect.gain","observed_plugin_name":"Gain",\
                "observed_slot":1,"select_trace":{"write_source":"ax_exact_slot_popup"},\
                "write_source":"ax_exact_slot_popup","verify_source":"ax_plugin_inventory"}
                """,
            readback: "{}"
        ),
        // ProjectBounce.run → State A: the header read from the written file matches the request.
        .projectBounce: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","operation":"project.bounce",\
                "path":"/Users/qualification/exports/mix.wav","size_bytes":576044,\
                "file_type":"wav","bit_depth":"24","sample_rate":48000,"channel_count":2,\
                "frame_count":96000,"duration_seconds":2.0,"source":"file_header",\
                "matches_request":true,"replaced_existing":false,"elapsed_seconds":9.4}
                """,
            readback: "{}"
        ),
        // ProjectExportExecutor.aggregate → logic_pro_mcp_export_run.v1, completed
        // fresh run: one project, one bounced+verified artifact (state A,
        // bounce_fired true, on-disk logic_audio evidence). uncertain/failed 0.
        .projectExportRun: SemanticOracleFixture(
            response: """
                {"schema":"logic_pro_mcp_export_run.v1","run_id":"run-1","mode":"run",\
                "confirmed":true,"status":"completed","success":true,"terminal":false,\
                "safe_to_retry":false,"human_intervention_required":false,\
                "human_intervention_requests":0,"human_dependent_transitions":0,\
                "output_root":"/Users/qualification/exports","collision_policy":"fail_if_exists",\
                "project_count":1,"artifacts_total":1,"artifacts_verified":1,\
                "artifacts_skipped":0,"artifacts_uncertain":0,"artifacts_failed":0,\
                "projects":[{"index":0,"project_path":"/Users/qualification/a.logicx",\
                "display_name":"a","observed_project_path":"/Users/qualification/a.logicx",\
                "identity_verified":true,"opened":true,\
                "artifacts":[{"kind":"bounce","path":"/Users/qualification/exports/a.wav",\
                "state":"A","verified":true,"bounce_fired":true,"error":null,"reason":null,\
                "evidence":{"exists":true,"file_size_bytes":2400044,"duration_seconds":12.5,\
                "sample_rate":48000,"channel_count":2,"silence_ratio":0.02,"peak_dbfs":-1.0,\
                "verification_status":"pass","verification_reasons":[],"source":"logic_audio"}}]}],\
                "next_safe_action":"verify_artifacts_with_logic_audio"}
                """,
            readback: "{}"
        ),
        // ProjectExportExecutor.aggregate via export_resume → same schema, mode
        // "resume". A completed resume where the artifact was already present and
        // verified: state A, bounce_fired FALSE (skipped, not re-bounced),
        // artifacts_skipped 1 / artifacts_verified 0 — a legitimate completed run
        // with zero verified (the resume idempotency path).
        .projectExportResume: SemanticOracleFixture(
            response: """
                {"schema":"logic_pro_mcp_export_run.v1","run_id":"run-2","mode":"resume",\
                "confirmed":true,"status":"completed","success":true,"terminal":false,\
                "safe_to_retry":false,"human_intervention_required":false,\
                "human_intervention_requests":0,"human_dependent_transitions":0,\
                "output_root":"/Users/qualification/exports","collision_policy":"skip_existing",\
                "project_count":1,"artifacts_total":1,"artifacts_verified":0,\
                "artifacts_skipped":1,"artifacts_uncertain":0,"artifacts_failed":0,\
                "projects":[{"index":0,"project_path":"/Users/qualification/a.logicx",\
                "display_name":"a","observed_project_path":"/Users/qualification/a.logicx",\
                "identity_verified":true,"opened":true,\
                "artifacts":[{"kind":"bounce","path":"/Users/qualification/exports/a.wav",\
                "state":"A","verified":true,"bounce_fired":false,"error":null,\
                "reason":"already_present_verified",\
                "evidence":{"exists":true,"file_size_bytes":2400044,"duration_seconds":12.5,\
                "sample_rate":48000,"channel_count":2,"silence_ratio":0.02,"peak_dbfs":-1.0,\
                "verification_status":"pass","verification_reasons":[],"source":"logic_audio"}}]}],\
                "next_safe_action":"verify_artifacts_with_logic_audio"}
                """,
            readback: "{}"
        ),
        // ProjectDispatcher.handleCleanupApply State A: one rename target reached
        // verified State A through the delegated track.rename path (key is `op`, not
        // `operation`). applied/target_track_indices are non-empty.
        .projectCleanupApply: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A","op":"project.cleanup_apply",\
                "step_id":"rename_track_0","tool":"logic_tracks","command":"rename",\
                "target_track_indices":[0],\
                "applied":[{"track_index":0,"new_name":"Lead Synth",\
                "result":"{\\"success\\":true,\\"verified\\":true,\\"state\\":\\"A\\"}"}],\
                "verify_source":"track.rename ax_readback"}
                """,
            readback: "{}"
        ),
        // AccessibilityChannel+Editing.defaultToggleStepInputKeyboard State A: the
        // Step Input Keyboard window open-state flipped (observed_open:true ==
        // !previous_open:false), verified via the live AX window list.
        .editToggleStepInput: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A",\
                "operation":"edit.toggle_step_input","previous_open":false,\
                "observed_open":true,"via":"window-menu"}
                """,
            readback: "{}"
        ),
        // AccessibilityChannel+Regions.defaultMoveSelectedRegionToPlayhead State A: the SAME region
        // (same name, same track index) is selected before and after the Edit > Move > To Playhead
        // click, and its start bar landed on the playhead. The one-bar gap between post_start_bar
        // and playhead_bar is deliberate — it is inside the snap-rounding tolerance the handler
        // allows, so a fixture that used an exact match would not exercise the tolerance at all.
        .editMoveToPlayhead: SemanticOracleFixture(
            response: """
                {"success":true,"verified":true,"state":"A",\
                "via":"applescript_menu","region_name":"MIDI Region",\
                "post_region_name":"MIDI Region","pre_track_index":3,"post_track_index":3,\
                "pre_start_bar":1,"post_start_bar":9,"playhead_bar":9,\
                "requested":9,"observed":9}
                """,
            readback: "{}"
        ),
        // #862 live en-US one-step State A (2026-09-27): one requested right-
        // bank step produced a fresh, changed MCU LCD upper row and the final
        // eight strip labels. The other nine locale records carry the same keys.
        .mixerBank: SemanticOracleFixture(
            response: #"{"success":true,"verified":true,"state":"A","operation":"mixer.bank","channel":"MCU","direction":"right","bank_bookkeeping_before":0,"bank_bookkeeping_after":1,"bank_presses_sent":1,"banks_moved":1,"banks_requested":1,"bank_steps_disambiguated":0,"bank_probe_unresolved":false,"step_windows":["DelCls DelCls DelCls StdGrn StdGrn StdGrn StdGrn StdGrn "],"requested_step_windows":["DelCls DelCls DelCls StdGrn StdGrn StdGrn StdGrn StdGrn "],"upper_row_writes_observed":2,"window_before":"AbsZer Audio1 DelCls DelCls DelCls DelCls DelCls DelCls ","window_after":"DelCls DelCls DelCls StdGrn StdGrn StdGrn StdGrn StdGrn ","strips":["DelCls","DelCls","DelCls","StdGrn","StdGrn","StdGrn","StdGrn","StdGrn"],"verify_source":"mcu_lcd_upper_row"}"#,
            readback: "{}"
        ),
        // #291 repository-contract fixture for the declared Bus 1 -> Stereo
        // Output State-A envelope. It neither supplies nor replaces native
        // candidate/log/hash evidence.
        .mixerSetOutputVerified: SemanticOracleFixture(
            response: #"{"success":true,"verified":true,"state":"A","operation":"mixer.set_output_verified","mixer_strip_index":12,"destination":{"kind":"stereo_output"},"before":{"kind":"bus","number":1},"after":{"kind":"stereo_output"},"changed":true,"write_attempted":true,"strip_count_before":38,"strip_count_after":38,"menu_path":["출력","Stereo Output"],"popup_menu_state":"closed","verify_source":"ax_output_slot"}"#,
            readback: "{}"
        ),
    ]
}
