# Command parameters

<!-- Generated from the operation registry by CommandSchemaProjection.parameterTable. Do not edit; run `LPM_WRITE_GENERATED_DOCS=1 swift test --filter Issue957` to regenerate. -->

Each command's accepted parameters and the registry's policy words for it. "Closed" means a key the row does not list is refused: by the server's generic strict-parameter gate, or, for the keys a dispatcher answers with its own error (such as `port` on `logic_midi` `list_ports`), which that gate forwards, by the dispatcher; "open" means that gate does not run for the row, and the command's dispatcher still validates its parameters. The table assumes strict parameter checking, the default; `LOGIC_MCP_ADR003_STRICT_PARAMS=0` turns the gate off and opens every row. A parameter followed by a kind (`bar: integer`) is one whose value of another type the dispatcher refuses before any channel runs; a parameter with no kind is one the dispatcher coerces, defaults or ignores, and the registry gives the reason. "Required" lists the groups of which one key must be present; it also names an optional parameter's companions as `if key: companion`. Both come from `OperationRegistry.parameterContracts`, which a census drives against every dispatcher. A list in parentheses is the only values the dispatcher takes, read from the dispatcher's own constant. This is a projection of `OperationRegistry`, not a second source, and not qualification evidence.

## `logic_audio`

| Command | Parameters | Required | Unknown parameters | Mutability | Confirmation | Target | Verification | Retry | Availability |
|---|---|---|---|---|---|---|---|---|---|
| `analyze_file` | `expected_channel_count`, `expected_duration_seconds`, `expected_sample_rate`, `max_decoded_frames`, `max_duration_drift_seconds`, `max_input_duration_seconds`, `max_input_file_size_bytes`, `max_peak_dbfs`, `max_silence_ratio`, `maximum_decoded_frames`, `maximum_duration_drift_seconds`, `maximum_input_duration_seconds`, `maximum_input_file_size_bytes`, `maximum_peak_dbfs`, `maximum_silence_ratio`, `min_duration_seconds`, `min_file_size_bytes`, `minimum_duration_seconds`, `minimum_file_size_bytes`, `near_silence_dbfs`, `near_silence_threshold_dbfs`, `output_root`, `path` | none | closed | read_only | none | none | none | never_automatic | default_install |
| `analyze_spectrum` | `path`, `target_curve`: array | `path` | closed | read_only | none | none | none | never_automatic | default_install |
| `compare_spectra` | `after_path`, `before_path`, `comparison_mode`: string (absolute, spectral_shape, spectral_tilt, spectral_centroid, dominant_peak), `output_root` | `before_path`; `after_path` | closed | read_only | none | none | none | never_automatic | default_install |
| `recommend_compressor` | `path` | `path` | closed | read_only | none | none | none | never_automatic | default_install |
| `recommend_eq` | `minimum_level`: number, `path` | `path` | closed | read_only | none | none | none | never_automatic | default_install |

## `logic_edit`

| Command | Parameters | Required | Unknown parameters | Mutability | Confirmation | Target | Verification | Retry | Availability |
|---|---|---|---|---|---|---|---|---|---|
| `bounce_in_place` | none | none | closed | mutating | none | none | none | never_automatic | default_install |
| `copy` | none | none | closed | mutating | none | none | none | never_automatic | default_install |
| `create_region` | `name`: string, `start_bar`: integer, `track`: integer, `track_name`: string | `track`; `track_name`; `start_bar` | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `cut` | none | none | closed | mutating | none | none | none | never_automatic | default_install |
| `delete` | none | none | closed | mutating | none | none | none | never_automatic | default_install |
| `duplicate` | `scope`: string (selection, all_regions) | none | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `join` | none | none | closed | mutating | none | none | none | never_automatic | default_install |
| `move_to_playhead` | none | none | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `normalize` | none | none | closed | mutating | none | none | none | never_automatic | default_install |
| `paste` | none | none | closed | mutating | none | none | none | never_automatic | default_install |
| `quantize` | `grid`: string (1/1, 1/2, 1/4, 1/8, 1/16, 1/32, 1/64, 1/4T, 1/8T, 1/16T), `value`: string (1/1, 1/2, 1/4, 1/8, 1/16, 1/32, 1/64, 1/4T, 1/8T, 1/16T) | `value` or `grid` | closed | mutating | none | none | none | never_automatic | default_install |
| `read_chords` | none | none | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `redo` | none | none | closed | mutating | none | none | none | never_automatic | default_install |
| `region_tempo` | `confirmed`: boolean, `delete_flex_markers`: boolean, `flex`: boolean, `smart_tempo`: string | if `delete_flex_markers`: `confirmed` and `smart_tempo`; if `flex`: `confirmed`; if `smart_tempo`: `confirmed` | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `rename_region` | `current_name`: string, `name`: string, `replace_existing`: boolean, `start_bar`: integer, `track`: integer | `track`; `start_bar`; `current_name`; `name` | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `select_all` | none | none | closed | mutating | none | none | none | never_automatic | default_install |
| `split` | none | none | closed | mutating | none | none | none | never_automatic | default_install |
| `toggle_step_input` | none | none | closed | mutating | none | none | none | never_automatic | default_install |
| `undo` | none | none | closed | mutating | none | none | none | never_automatic | default_install |
| `write_chord` | `bar`: integer, `bass`: string, `beat`: integer, `extensions`: array, `quality`: string (major, minor, sus2, sus4, 5, augmented, diminished), `replace_existing`: boolean, `root`: string | `bar`; `root`; `quality` | closed | mutating | none | none | readback_required | never_automatic | default_install |

## `logic_midi`

| Command | Parameters | Required | Unknown parameters | Mutability | Confirmation | Target | Verification | Retry | Availability |
|---|---|---|---|---|---|---|---|---|---|
| `create_virtual_port` | `name` | none | closed | mutating | none | none | none | never_automatic | default_install |
| `export_track_midi` | `allow_temporary_track_rename`: boolean, `path`: string, `project_ref`: string, `target_ref`: string | `project_ref`; `target_ref`; `path` | closed | mutating | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `import_file` | `path`: string | `path` | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `list_ports` | none | none | closed | read_only | none | none | none | never_automatic | default_install |
| `mmc_locate` | `bar`: integer, `time` | `bar` or `time` | closed | mutating | none | none | best_effort | never_automatic | default_install |
| `mmc_play` | none | none | closed | mutating | none | none | none | never_automatic | default_install |
| `mmc_record` | none | none | closed | mutating | none | none | none | never_automatic | default_install |
| `mmc_stop` | none | none | closed | mutating | none | none | none | never_automatic | default_install |
| `play_sequence` | `notes`: string, `port`: string (keycmd, midi) | `notes` | closed | mutating | none | none | none | never_automatic | default_install |
| `read_region_events` | `region_ref`: string, `sequence_ref`: string | `region_ref` | closed | read_only | none | none | none | never_automatic | default_install |
| `read_selected_region_events` | none | none | closed | read_only | none | none | none | never_automatic | default_install |
| `read_track_notes` | `allow_temporary_track_rename`: boolean, `project_ref`: string, `target_ref`: string | `project_ref`; `target_ref` | closed | mutating | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `send_aftertouch` | `channel`: integer, `port`: string (keycmd, midi), `value`: integer | `value` | closed | mutating | none | none | none | never_automatic | default_install |
| `send_cc` | `channel`: integer, `controller`: integer, `port`: string (keycmd, midi), `value`: integer | `controller`; `value` | closed | mutating | none | none | none | never_automatic | default_install |
| `send_chord` | `channel`: integer, `duration_ms`: integer, `notes`: listOrString, `port`: string (keycmd, midi), `velocity`: integer | `notes` | closed | mutating | none | none | none | never_automatic | default_install |
| `send_note` | `channel`: integer, `duration_ms`: integer, `note`: integer, `port`: string (keycmd, midi), `velocity`: integer | `note` | closed | mutating | none | none | none | never_automatic | default_install |
| `send_pitch_bend` | `channel`: integer, `port`: string (keycmd, midi), `signed_value`, `value`: integer | `value` or `signed_value` | closed | mutating | none | none | none | never_automatic | default_install |
| `send_program_change` | `channel`: integer, `port`: string (keycmd, midi), `program`: integer | `program` | closed | mutating | none | none | none | never_automatic | default_install |
| `send_sysex` | `bytes`, `data` | `bytes` or `data` | closed | mutating | none | none | none | never_automatic | default_install |
| `step_input` | `duration`: stringOrInteger, `note`: integer | `note`; `duration` | closed | mutating | none | none | none | never_automatic | default_install |
| `transform_region` | `action`: string, `pivot`: integer, `plan_ref`: string, `region_ref`: string, `save_project`: boolean, `scale_percent`: integer, `semitones`: integer, `velocity`: integer | `action`; `region_ref` or `plan_ref` | closed | mutating | none | none | readback_required | never_automatic | default_install |

## `logic_mixer`

| Command | Parameters | Required | Unknown parameters | Mutability | Confirmation | Target | Verification | Retry | Availability |
|---|---|---|---|---|---|---|---|---|---|
| `bank` | `count`: integer, `direction`: scalar (left, right) | `direction` | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `ensure_aux_bus_verified` | `allow_create_aux`: boolean, `bus`: integer, `confirmed`: boolean, `confirmed_plan_hash`: string, `idempotency_key`: string, `level_db`: scalar, `name`: string, `output`: object, `project_ref`, `target_ref`, `track`: integer, `via`: string (send, output) | `track` or `target_ref`; if `confirmed`: `confirmed_plan_hash` and `idempotency_key`; if `confirmed_plan_hash`: `confirmed` and `idempotency_key`; if `idempotency_key`: `confirmed` and `confirmed_plan_hash` | closed | mutating | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `get_input_bus_verified` | `project_ref`, `target_ref`: string | `target_ref` | closed | read_only | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `get_output_verified` | `project_ref`, `target_ref`: string | `target_ref` | closed | read_only | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `get_send_bypass_verified` | `ordinal`: integer, `project_ref`, `target_ref`: string | `target_ref`; `ordinal` | closed | read_only | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `get_send_destination_verified` | `ordinal`: integer, `project_ref`, `target_ref`: string | `target_ref`; `ordinal` | closed | read_only | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `get_side_chain_verified` | `plugin_name`: string, `project_ref`, `slot`: integer, `target_ref`, `track`: integer | `track` or `target_ref`; `slot`; `plugin_name` | closed | mutating | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `insert_plugin` | `channel_configuration`, `configuration`, `confirmed`: boolean, `expected_input_bus`: integer, `index`: integer, `insert`: integer, `name`, `plugin`, `plugin_name`, `project_ref`, `slot`: integer, `target_ref`, `track`: integer, `track_index`: integer | `track` or `track_index` or `index` or `target_ref`; `plugin_name` or `plugin` or `name` | closed | mutating | l2 | accepts_stable_target | readback_required | never_automatic | default_install |
| `remove_aux_bus_verified` | `confirmed`: boolean, `receipt`: string | `receipt` | closed | mutating | l2 | none | readback_required | never_automatic | default_install |
| `remove_plugin` | `confirmed`: boolean, `plugin_name`: string, `project_ref`, `slot`: integer, `target_ref`, `track`: integer | `track` or `target_ref`; `slot`; `plugin_name` | closed | mutating | l2 | accepts_stable_target | readback_required | never_automatic | default_install |
| `set_input_bus_verified` | `destination`: object, `expected_current`: object, `inverse_id`: string, `project_ref`, `replace_existing`: boolean, `target_ref`: string | `target_ref`; `destination`; `expected_current`; `replace_existing` | closed | mutating | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `set_master_volume` | `level_db`: scalar | `level_db` | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `set_output_verified` | `destination`: object, `expected_current`: object, `index`: integer, `inverse_id`: string, `project_ref`, `target_ref`, `track`: integer | `index` or `track` or `target_ref`; `destination` | closed | mutating | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `set_pan` | `index`: integer, `pan`: number, `project_ref`, `target_ref`, `track`: integer, `value`: number | `index` or `track` or `target_ref`; `value` or `pan` | closed | mutating | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `set_send_bypass_verified` | `bypassed`: boolean, `expected_current`: boolean, `ordinal`: integer, `project_ref`, `target_ref`: string | `target_ref`; `ordinal`; `bypassed`; `expected_current` | closed | mutating | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `set_send_level_verified` | `expected_current`: string, `level_db`: string, `ordinal`: integer, `project_ref`, `target_ref`: string | `target_ref`; `ordinal`; `level_db`; `expected_current` | closed | mutating | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `set_send_mode_verified` | `expected_current`: string, `mode`: string, `ordinal`: integer, `project_ref`, `target_ref`: string | `target_ref`; `ordinal`; `mode`; `expected_current` | closed | mutating | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `set_send_output_verified` | `allow_create_aux`: boolean, `destination`: object, `expected_current`: object, `inverse_id`: string, `ordinal`: integer, `project_ref`, `replace_existing`: boolean, `target_ref`: string | `target_ref`; `ordinal`; `destination`; `expected_current`; `replace_existing` | closed | mutating | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `set_side_chain_verified` | `expected_current`: object, `inverse_id`: string, `plugin_name`: string, `project_ref`, `slot`: integer, `source`: object, `target_ref`, `track`: integer | `track` or `target_ref`; `slot`; `plugin_name`; `source` | closed | mutating | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `set_volume` | `index`: integer, `level_db`: scalar, `project_ref`, `target_ref`, `track`: integer | `index` or `track` or `target_ref`; `level_db` | closed | mutating | none | accepts_stable_target | readback_required | never_automatic | default_install |

## `logic_navigate`

| Command | Parameters | Required | Unknown parameters | Mutability | Confirmation | Target | Verification | Retry | Availability |
|---|---|---|---|---|---|---|---|---|---|
| `capture_markers` | none | none | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `create_marker` | `name` | none | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `delete_marker` | `index`: integer | `index` | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `goto_bar` | `bar`: integer | `bar` | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `goto_marker` | `index`: integer, `name` | `index` or `name` | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `rename_marker` | `index`: integer, `name`: scalar | `index`; `name` | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `set_zoom` | `axis`: string (horizontal, vertical), `direction`, `level` | `level` or `direction` | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `toggle_view` | `view`, `visible`: boolean | `view` | closed | mutating | none | none | none | never_automatic | default_install |
| `zoom_to_fit` | none | none | closed | mutating | none | none | readback_required | never_automatic | default_install |

## `logic_plugins`

| Command | Parameters | Required | Unknown parameters | Mutability | Confirmation | Target | Verification | Retry | Availability |
|---|---|---|---|---|---|---|---|---|---|
| `apply_parameters_verified` | `changes`: array, `confirmed`: boolean, `idempotency_key`: string, `insert`: integer, `project_ref`, `recommendation`: object, `reset`: boolean, `target_ref`: string | `target_ref`; `idempotency_key`; `changes` or `reset` | closed | mutating | l2 | accepts_stable_target | readback_required | never_automatic | default_install |
| `get_channel_eq_state_verified` | `insert`: integer, `plugin`: string, `plugin_id`: string, `plugin_name`: string, `project_expected_path`: string, `project_ref`, `target_ref`: string, `track`: integer | `target_ref` | closed | read_only | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `get_host_parameter_manifest` | `expected_build_fingerprint`: string, `insert`: integer, `plugin`: string, `plugin_id`: string, `plugin_name`: string, `project_ref`, `target_ref`: string, `track`: integer | `target_ref`; `expected_build_fingerprint` | closed | read_only | none | accepts_stable_target | none | never_automatic | default_install |
| `get_inventory` | `index`, `project_ref`, `reveal_mixer`: boolean, `target_ref`, `track`, `track_index` | `index` or `track` or `track_index` or `target_ref` | closed | read_only | none | accepts_stable_target | none | never_automatic | default_install |
| `get_param_verified` | `insert`: integer, `param`: string, `plugin`: string, `plugin_id`: string, `plugin_name`: string, `project_ref`, `target_ref`: string, `track`: integer, `unit`: string | `target_ref`; `param` | closed | read_only | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `get_parameters_verified` | `compare_to`: array, `insert`: integer, `project_ref`, `target_ref`: string | `target_ref` | closed | read_only | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `insert_verified` | `expected_name`, `insert`, `mode`, `plugin`, `plugin_id`, `plugin_name`, `project_expected_path`, `project_ref`, `slot`, `target_ref`, `track` | `track` or `target_ref`; `insert` or `slot` or `target_ref`; `plugin` or `plugin_id` or `plugin_name`; `expected_name` or `target_ref`; `mode`; `project_expected_path` | closed | mutating | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `plan_parameter_changes` | `changes`: array, `insert`: integer, `plugin`: string, `plugin_id`: string, `plugin_name`: string, `project_ref`, `target_ref`: string, `track`: integer | `target_ref`; `changes` | closed | read_only | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `set_bypass_verified` | `bypassed`: boolean, `project_ref`, `slot`: integer, `target_ref`: string | `target_ref`; `slot`; `bypassed` | closed | mutating | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `set_eq_band_verified` | `band`, `insert`, `mode`, `parameter`, `project_expected_path`, `project_ref`, `target_ref`, `track`, `unit`, `value` | `track` or `target_ref`; `insert` or `target_ref`; `band`; `parameter`; `value`; `unit`; `mode`; `project_expected_path` | closed | mutating | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `set_param_verified` | `insert`, `mode`, `param`, `plugin`, `plugin_id`, `plugin_name`, `project_expected_path`, `project_ref`, `target_ref`, `track`, `unit`, `value` | `track` or `target_ref`; `insert` or `target_ref`; `plugin` or `plugin_id` or `plugin_name`; `param`; `value`; `mode`; `project_expected_path` | closed | mutating | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `undo_parameters_verified` | `idempotency_key`: string, `insert`: integer, `project_ref`, `target_ref`: string | `target_ref`; `idempotency_key` | closed | mutating | none | accepts_stable_target | readback_required | never_automatic | default_install |

## `logic_project`

| Command | Parameters | Required | Unknown parameters | Mutability | Confirmation | Target | Verification | Retry | Availability |
|---|---|---|---|---|---|---|---|---|---|
| `apply_session_repair` | `confirmed`, `digest`, `idempotency_key`, `plan_id` | `plan_id`; `digest`; `confirmed`; `idempotency_key` | closed | mutating | l1 | none | readback_required | never_automatic | default_install |
| `audit` | none | none | closed | read_only | none | none | none | never_automatic | default_install |
| `bounce` | `bit_depth`, `file_type`, `filename`, `output_dir`, `overwrite`, `path`, `project_ref`, `range`, `sample_rate`, `timeout_seconds` | `output_dir`; `filename`; `file_type`; `bit_depth`; `sample_rate` | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `cleanup_apply` | `confirmed`: boolean, `name`, `names`, `new_name`, `stepId`, `step_id` | `step_id` or `stepId`; `confirmed` | closed | mutating | l1 | none | readback_required | never_automatic | default_install |
| `cleanup_plan` | none | none | closed | read_only | none | none | none | never_automatic | default_install |
| `close` | `confirmed`: boolean, `path`: scalar, `project_ref`, `saving`: string | none | closed | mutating | l3 | none | readback_required | never_automatic | default_install |
| `export_plan` | `artifact`, `artifacts`, `bit_depth`, `collision_policy`, `kind`, `naming_policy`, `outputRoot`, `output_root`, `path`, `project`, `projects`, `range`, `sample_rate` | `projects` or `project` or `path`; `output_root` or `outputRoot` | closed | read_only | none | none | none | never_automatic | default_install |
| `export_resume` | `artifact`, `artifacts`, `bit_depth`, `collision_policy`, `confirmed`: boolean, `kind`, `naming_policy`, `outputRoot`, `output_root`, `path`, `project`, `projects`, `range`, `sample_rate` | `projects` or `project` or `path`; `output_root` or `outputRoot` | closed | mutating | l2 | none | readback_required | never_automatic | default_install |
| `export_run` | `artifact`, `artifacts`, `bit_depth`, `collision_policy`, `confirmed`: boolean, `kind`, `naming_policy`, `outputRoot`, `output_root`, `path`, `project`, `projects`, `range`, `sample_rate` | `projects` or `project` or `path`; `output_root` or `outputRoot` | closed | mutating | l2 | none | readback_required | never_automatic | default_install |
| `get_regions` | none | none | closed | read_only | none | none | none | never_automatic | default_install |
| `inspect_session` | `allow_ui_navigation`: boolean, `domains`, `project_ref`, `scope`, `snapshot_id` | none | closed | read_only | none | none | none | never_automatic | default_install |
| `is_running` | none | none | closed | read_only | none | none | none | never_automatic | default_install |
| `launch` | none | none | closed | mutating | l1 | none | readback_required | never_automatic | default_install |
| `new` | none | none | closed | mutating | l1 | none | readback_required | never_automatic | default_install |
| `offline_edit` | `confirmed`: boolean, `destination`, `edits`: array, `mode`, `organize_plan`, `owned`, `repair_plan`, `source` | `source`; `confirmed`; `destination` or `owned`; `edits` or `mode` | closed | mutating | l1 | none | readback_required | never_automatic | default_install |
| `offline_read` | `midi_destination`, `midi_region`, `path` | `path`; if `midi_destination`: `midi_region`; if `midi_region`: `midi_destination` | closed | read_only | none | none | none | never_automatic | default_install |
| `open` | `confirmed`: boolean, `path`: scalar | `path` | closed | mutating | l2 | none | readback_required | never_automatic | default_install |
| `organize_plan` | `capture_current`: boolean, `detail`: string (changes), `exclude`, `group_colors`, `group_order`, `order`, `overrides`, `path`, `snapshot_id`: string, `stack_type`, `steps` | `snapshot_id` or `path` or `capture_current` | closed | read_only | none | none | none | never_automatic | default_install |
| `plan_session_repair` | `allow_create_aux`, `allow_replace_send`, `allow_stack_membership_change`, `digest`, `names`, `on_ambiguity`, `plan_id`, `policy`, `snapshot_id` | `plan_id` or `snapshot_id` and `policy` | closed | read_only | none | none | none | never_automatic | default_install |
| `quit` | `confirmed`: boolean, `saving`: string | none | closed | mutating | l3 | none | readback_required | never_automatic | default_install |
| `save` | `path`: scalar, `project_ref` | none | closed | mutating | l1 | none | readback_required | never_automatic | default_install |
| `save_as` | `confirmed`: boolean, `path`: scalar | `path` | closed | mutating | l2 | none | readback_required | never_automatic | default_install |
| `set_tempo_event` | `bpm`: number, `confirmed`: boolean, `events`: array, `generation`: string, `path`: string, `position`: string | `generation`; `path`; `position`; `events`; `bpm`; `confirmed` | closed | mutating | l1 | none | readback_required | never_automatic | default_install |
| `tempo_mode` | `confirmed`: boolean, `mode`: string (keep, adapt, automatic) | if `confirmed`: `mode`; if `mode`: `confirmed` | closed | mutating | l1 | none | readback_required | never_automatic | default_install |

## `logic_system`

| Command | Parameters | Required | Unknown parameters | Mutability | Confirmation | Target | Verification | Retry | Availability |
|---|---|---|---|---|---|---|---|---|---|
| `clear_traces` | `confirmed`: boolean | `confirmed` | closed | read_only | l2 | none | none | never_automatic | default_install |
| `dialog_respond` | `button`: string, `confirm`: boolean, `dialog_ref`: string, `label`: string | `dialog_ref`; `button` or `label` | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `dialog_state` | none | none | closed | read_only | none | none | none | never_automatic | default_install |
| `doctor` | `report`: boolean | none | closed | read_only | none | none | none | never_automatic | default_install |
| `export_support_bundle` | `dir`: string | none | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `get_trace` | `trace_id`: string | `trace_id` | closed | read_only | none | none | none | never_automatic | default_install |
| `health` | none | none | closed | read_only | none | none | none | never_automatic | default_install |
| `help` | `category` | none | closed | read_only | none | none | none | never_automatic | default_install |
| `list_recent_traces` | `limit`: integer | none | closed | read_only | none | none | none | never_automatic | default_install |
| `permissions` | `request`: boolean | none | closed | read_only | none | none | none | never_automatic | default_install |
| `refresh_cache` | none | none | closed | read_only | none | none | none | never_automatic | default_install |
| `saga_cancel` | `idempotency_key`: string | `idempotency_key` | open | mutating | none | none | readback_required | never_automatic | default_install |
| `saga_execute` | `confirmed_plan_hash`: string, `idempotency_key`: string, `steps`: array | `idempotency_key`; `steps` | open | mutating | none | none | readback_required | never_automatic | default_install |
| `saga_preflight` | `idempotency_key`: string, `steps`: array | `idempotency_key`; `steps` | open | read_only | none | none | none | never_automatic | default_install |
| `saga_status` | `idempotency_key`: string | `idempotency_key` | open | read_only | none | none | none | never_automatic | default_install |
| `setup_arm_key` | `consent` | none | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `setup_control_surface` | `consent`, `surface` | none | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `setup_midi_key_commands` | `consent`: string (true), `mode`: string (check, apply) | `consent`; `mode` | closed | mutating | none | none | readback_required | never_automatic | default_install |

## `logic_tracks`

| Command | Parameters | Required | Unknown parameters | Mutability | Confirmation | Target | Verification | Retry | Availability |
|---|---|---|---|---|---|---|---|---|---|
| `arm` | `enabled`: booleanLike, `index`: integer, `project_ref`, `target_ref`, `track`: integer | `index` or `track` or `target_ref` | closed | mutating | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `arm_only` | `index`: integer, `project_ref`, `target_ref`, `track`: integer | `index` or `track` or `target_ref` | closed | mutating | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `create_audio` | none | none | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `create_drummer` | none | none | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `create_external_midi` | none | none | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `create_instrument` | none | none | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `delete` | `expected_name`, `index`: integer, `project_ref`, `target_ref`, `track`: integer | `index` or `track` or `target_ref`; `expected_name` or `target_ref` | closed | mutating | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `duplicate` | `expected_name`, `index`: integer, `project_ref`, `target_ref`, `track`: integer | `index` or `track` or `target_ref`; `expected_name` or `target_ref` | closed | mutating | none | accepts_stable_target | none | never_automatic | default_install |
| `list_library` | `mode` | none | closed | read_only | none | none | none | never_automatic | default_install |
| `mute` | `enabled`: booleanLike, `index`: integer, `project_ref`, `target_ref`, `track`: integer | `index` or `track` or `target_ref` | closed | mutating | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `record_sequence` | `bar`: integer, `instrument`, `instrument_path`, `notes`: string, `target_expected_name`: string, `target_track`: integer, `tempo`: number | `notes`; if `target_expected_name`: `target_track`; if `target_track`: `target_expected_name` | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `rename` | `index`: integer, `name`: scalar, `project_ref`, `target_ref`, `track`: integer | `index` or `track` or `target_ref`; `name` | closed | mutating | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `resolve_path` | `path`: scalar | `path` | closed | read_only | none | none | none | never_automatic | default_install |
| `scan_library` | `mode` | none | closed | read_only | none | none | none | never_automatic | default_install |
| `scan_plugin_presets` | `mode`, `plugin`, `submenuOpenDelayMs`: integer | none | closed | read_only | none | none | none | never_automatic | default_install |
| `select` | `index`: integer, `name`, `project_ref`, `target_ref`, `track`: integer | `index` or `track` or `name` or `target_ref` | closed | mutating | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `set_automation` | `index`: integer, `mode`: scalar (read, write, touch, latch, trim), `project_ref`, `target_ref`, `track`: integer | `index` or `track` or `target_ref`; `mode` | closed | mutating | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `set_color_verified` | `color`: integer, `colors`: array, `confirmed`: boolean, `expected_before`: integer, `project_ref`, `save`: boolean, `target_ref`: string | `target_ref` and `color` and `expected_before` or `colors`; `confirmed`; `save` | closed | mutating | l2 | accepts_stable_target | readback_required | never_automatic | default_install |
| `set_input_monitoring` | `enabled`: booleanLike, `expected_name`, `index`: integer, `project_ref`, `target_ref`, `track`: integer | `index` or `track` or `target_ref`; `enabled`; `expected_name` or `target_ref` | closed | mutating | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `set_instrument` | `category`, `expected_name`, `index`: integer, `path`, `preset`, `project_ref`, `target_ref` | `index` or `target_ref`; `path` or `category` and `preset`; `expected_name` or `target_ref` | closed | mutating | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `solo` | `enabled`: booleanLike, `index`: integer, `project_ref`, `target_ref`, `track`: integer | `index` or `track` or `target_ref` | closed | mutating | none | accepts_stable_target | readback_required | never_automatic | default_install |
| `sort_verified` | `confirmed`, `criterion`: scalar (midi_channel, audio_channel, output_channel, instrument_name, track_name, used, creation_date), `expected_order`: array | `criterion`; `expected_order` | closed | mutating | l2 | none | readback_required | never_automatic | default_install |
| `stack` | `action`: string (read, create, flatten, move, add, remove), `after_index`: integer, `confirmed`: boolean, `indices`: array, `kind`: string (folder, summing), `name`: string, `save`: boolean, `stack_index`: integer | `action` | closed | mutating | none | none | readback_required | never_automatic | default_install |

## `logic_transport`

| Command | Parameters | Required | Unknown parameters | Mutability | Confirmation | Target | Verification | Retry | Availability |
|---|---|---|---|---|---|---|---|---|---|
| `fast_forward` | none | none | closed | mutating | none | none | none | never_automatic | default_install |
| `fast_forward_continuous` | none | none | closed | mutating | none | none | none | never_automatic | default_install |
| `goto_position` | `bar`: integer, `position` | `bar` or `position` | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `pause` | none | none | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `play` | none | none | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `record` | none | none | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `rewind` | none | none | closed | mutating | none | none | none | never_automatic | default_install |
| `rewind_continuous` | none | none | closed | mutating | none | none | none | never_automatic | default_install |
| `set_cycle_range` | `end`: integer, `start`: integer | `start`; `end` | closed | mutating | none | none | none | never_automatic | unsupported |
| `set_tempo` | `bpm`: number, `tempo`: number | `bpm` or `tempo` | closed | mutating | none | none | none | never_automatic | default_install |
| `stop` | none | none | closed | mutating | none | none | readback_required | never_automatic | default_install |
| `toggle_autopunch` | none | none | closed | mutating | none | none | none | never_automatic | default_install |
| `toggle_count_in` | none | none | closed | mutating | none | none | none | never_automatic | default_install |
| `toggle_cycle` | none | none | closed | mutating | none | none | none | never_automatic | default_install |
| `toggle_metronome` | none | none | closed | mutating | none | none | readback_required | never_automatic | default_install |
