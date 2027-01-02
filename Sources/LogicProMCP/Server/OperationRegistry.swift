enum OperationID: String, CaseIterable, Codable, Sendable, Hashable {
    case transportPlay = "transport.play"
    case transportStop = "transport.stop"
    case transportRecord = "transport.record"
    case transportPause = "transport.pause"
    case transportRewind = "transport.rewind"
    case transportFastForward = "transport.fast_forward"
    case transportRewindContinuous = "transport.rewind_continuous"
    case transportFastForwardContinuous = "transport.fast_forward_continuous"
    case transportToggleCycle = "transport.toggle_cycle"
    case transportToggleMetronome = "transport.toggle_metronome"
    case transportSetTempo = "transport.set_tempo"
    case transportGotoPosition = "transport.goto_position"
    case transportSetCycleRange = "transport.set_cycle_range"
    case transportToggleCountIn = "transport.toggle_count_in"
    case transportToggleAutopunch = "transport.toggle_autopunch"
    case mixerSetVolume = "mixer.set_volume"
    case mixerSetPan = "mixer.set_pan"
    case mixerSetMasterVolume = "mixer.set_master_volume"
    case mixerInsertPlugin = "mixer.insert_plugin"
    case mixerRemovePlugin = "mixer.remove_plugin"
    case mixerBank = "mixer.bank"
    case mixerSetOutputVerified = "mixer.set_output_verified"
    case mixerGetOutputVerified = "mixer.get_output_verified"
    case mixerGetInputBusVerified = "mixer.get_input_bus_verified"
    case mixerSetInputBusVerified = "mixer.set_input_bus_verified"
    case mixerSetSendOutputVerified = "mixer.set_send_output_verified"
    case mixerGetSendDestinationVerified = "mixer.get_send_destination_verified"
    case mixerGetSendBypassVerified = "mixer.get_send_bypass_verified"
    case mixerSetSendBypassVerified = "mixer.set_send_bypass_verified"
    case mixerSetSendLevelVerified = "mixer.set_send_level_verified"
    case mixerSetSendModeVerified = "mixer.set_send_mode_verified"
    case mixerEnsureAuxBusVerified = "mixer.ensure_aux_bus_verified"
    case mixerRemoveAuxBusVerified = "mixer.remove_aux_bus_verified"
    case mixerGetSideChainVerified = "mixer.get_side_chain_verified"
    case mixerSetSideChainVerified = "mixer.set_side_chain_verified"
    case navigateGotoBar = "navigate.goto_bar"
    case navigateGotoMarker = "navigate.goto_marker"
    case navigateCaptureMarkers = "navigate.capture_markers"
    case navigateCreateMarker = "navigate.create_marker"
    case navigateDeleteMarker = "navigate.delete_marker"
    case navigateRenameMarker = "navigate.rename_marker"
    case navigateZoomToFit = "navigate.zoom_to_fit"
    case navigateSetZoom = "navigate.set_zoom"
    case navigateToggleView = "navigate.toggle_view"
    case audioAnalyzeFile = "audio.analyze_file"
    case audioAnalyzeSpectrum = "audio.analyze_spectrum"
    case audioRecommendEQ = "audio.recommend_eq"
    case audioRecommendCompressor = "audio.recommend_compressor"
    case audioCompareSpectra = "audio.compare_spectra"
    case systemHealth = "system.health"
    case systemDoctor = "system.doctor"
    case systemPermissions = "system.permissions"
    case systemDialogState = "system.dialog_state"
    case systemDialogRespond = "system.dialog_respond"
    case systemRefreshCache = "system.refresh_cache"
    case systemListRecentTraces = "system.list_recent_traces"
    case systemGetTrace = "system.get_trace"
    case systemClearTraces = "system.clear_traces"
    case systemExportSupportBundle = "system.export_support_bundle"
    case systemHelp = "system.help"
    case systemSagaPreflight = "system.saga_preflight"
    case systemSagaExecute = "system.saga_execute"
    case systemSagaStatus = "system.saga_status"
    case systemSagaCancel = "system.saga_cancel"
    case systemSetupArmKey = "system.setup_arm_key"
    case systemSetupMIDIKeyCommands = "system.setup_midi_key_commands"
    case systemSetupControlSurface = "system.setup_control_surface"
    case pluginsGetInventory = "plugins.get_inventory"
    case pluginsGetHostParameterManifest = "plugins.get_host_parameter_manifest"
    case pluginsGetParamVerified = "plugins.get_param_verified"
    case pluginsPlanParameterChanges = "plugins.plan_parameter_changes"
    case pluginsGetChannelEQStateVerified = "plugins.get_channel_eq_state_verified"
    case pluginsGetParametersVerified = "plugins.get_parameters_verified"
    case pluginsApplyParametersVerified = "plugins.apply_parameters_verified"
    case pluginsUndoParametersVerified = "plugins.undo_parameters_verified"
    case pluginsSetParamVerified = "plugins.set_param_verified"
    case pluginsSetEQBandVerified = "plugins.set_eq_band_verified"
    case pluginsInsertVerified = "plugins.insert_verified"
    case pluginsSetBypassVerified = "plugins.set_bypass_verified"
    case editUndo = "edit.undo"
    case editRedo = "edit.redo"
    case editCut = "edit.cut"
    case editCopy = "edit.copy"
    case editPaste = "edit.paste"
    case editDelete = "edit.delete"
    case editSelectAll = "edit.select_all"
    case editSplit = "edit.split"
    case editJoin = "edit.join"
    case editRegionTempo = "edit.region_tempo"
    case editQuantize = "edit.quantize"
    case editBounceInPlace = "edit.bounce_in_place"
    case editNormalize = "edit.normalize"
    case editDuplicate = "edit.duplicate"
    case editToggleStepInput = "edit.toggle_step_input"
    case editMoveToPlayhead = "edit.move_to_playhead"
    case editRenameRegion = "edit.rename_region"
    case editCreateRegion = "edit.create_region"
    case editWriteChord = "edit.write_chord"
    case editReadChords = "edit.read_chords"
    case projectNew = "project.new"
    case projectOpen = "project.open"
    case projectSave = "project.save"
    case projectSaveAs = "project.save_as"
    case projectClose = "project.close"
    case projectBounce = "project.bounce"
    case projectIsRunning = "project.is_running"
    case projectLaunch = "project.launch"
    case projectQuit = "project.quit"
    case projectGetRegions = "project.get_regions"
    case projectExportPlan = "project.export_plan"
    case projectExportRun = "project.export_run"
    case projectExportResume = "project.export_resume"
    case projectAudit = "project.audit"
    case projectCleanupPlan = "project.cleanup_plan"
    case projectInspectSession = "project.inspect_session"
    case projectOrganizePlan = "project.organize_plan"
    case projectPlanSessionRepair = "project.plan_session_repair"
    case projectApplySessionRepair = "project.apply_session_repair"
    case projectCleanupApply = "project.cleanup_apply"
    case projectOfflineRead = "project.offline_read"
    case projectTempoMode = "project.tempo_mode"
    case projectSetTempoEvent = "project.set_tempo_event"
    case projectOfflineEdit = "project.offline_edit"
    case midiSendNote = "midi.send_note"
    case midiSendChord = "midi.send_chord"
    case midiSendCC = "midi.send_cc"
    case midiSendProgramChange = "midi.send_program_change"
    case midiSendPitchBend = "midi.send_pitch_bend"
    case midiSendAftertouch = "midi.send_aftertouch"
    case midiSendSysEx = "midi.send_sysex"
    case midiPlaySequence = "midi.play_sequence"
    case midiImportFile = "midi.import_file"
    case midiExportTrackMIDI = "midi.export_track_midi"
    case midiReadTrackNotes = "midi.read_track_notes"
    case midiReadSelectedRegionEvents = "midi.read_selected_region_events"
    case midiReadRegionEvents = "midi.read_region_events"
    case midiTransformRegion = "midi.transform_region"
    case midiListPorts = "midi.list_ports"
    case midiCreateVirtualPort = "midi.create_virtual_port"
    case midiStepInput = "midi.step_input"
    case midiMMCPlay = "midi.mmc_play"
    case midiMMCStop = "midi.mmc_stop"
    case midiMMCRecord = "midi.mmc_record"
    case midiMMCLocate = "midi.mmc_locate"
    case tracksSetColorVerified = "tracks.set_color_verified"
    case tracksSelect = "tracks.select"
    case tracksCreateAudio = "tracks.create_audio"
    case tracksCreateInstrument = "tracks.create_instrument"
    case tracksCreateDrummer = "tracks.create_drummer"
    case tracksCreateExternalMIDI = "tracks.create_external_midi"
    case tracksDelete = "tracks.delete"
    case tracksDuplicate = "tracks.duplicate"
    case tracksRename = "tracks.rename"
    case tracksMute = "tracks.mute"
    case tracksSolo = "tracks.solo"
    case tracksArm = "tracks.arm"
    case tracksArmOnly = "tracks.arm_only"
    case tracksRecordSequence = "tracks.record_sequence"
    case tracksSortVerified = "tracks.sort_verified"
    case tracksStack = "tracks.stack"
    case tracksSetAutomation = "tracks.set_automation"
    case tracksSetInstrument = "tracks.set_instrument"
    case tracksSetInputMonitoring = "tracks.set_input_monitoring"
    case tracksListLibrary = "tracks.list_library"
    case tracksScanLibrary = "tracks.scan_library"
    case tracksResolvePath = "tracks.resolve_path"
    case tracksScanPluginPresets = "tracks.scan_plugin_presets"
}

enum ToolID: String, Sendable, Equatable {
    case logicTransport = "logic_transport"
    case logicMixer = "logic_mixer"
    case logicNavigate = "logic_navigate"
    case logicAudio = "logic_audio"
    case logicSystem = "logic_system"
    case logicPlugins = "logic_plugins"
    case logicEdit = "logic_edit"
    case logicProject = "logic_project"
    case logicMidi = "logic_midi"
    case logicTracks = "logic_tracks"
}

enum Mutability: Sendable, Equatable {
    case `mutating`
    case readOnly
}

enum ConfirmationPolicy: Sendable, Equatable {
    case none
    case l1
    case l2
    case l3
}

/// Whether an operation will ACCEPT a session-stable `target_ref` in place of a
/// raw index. Deliberately named `acceptsStableTarget` (PRD-007): the old
/// `requiresStableTarget` spelling claimed a requirement the registry never
/// enforced — these ops have always accepted a bare index too. What is actually
/// required of the index path is declared by `IndexBindingPolicy`, a separate
/// axis. No alias case: the rename is the point, so every stale use site breaks
/// at compile time rather than silently reading the old meaning.
enum TargetPolicy: Sendable, Equatable {
    case none
    case acceptsStableTarget
}

/// PRD-007 — what an index-keyed mutating operation demands before it will write
/// to a bare ordinal. Orthogonal to `TargetPolicy` (which describes what the op
/// accepts) and applied only when no `target_ref` is supplied.
///
/// The tiers form a ratchet: ops move `.legacyIndexAllowed` → `.corroborated` →
/// `.refRequired` as their index paths are closed, and each move is a registry
/// row flip whose census diff is the receipt.
enum IndexBindingPolicy: Sendable, Equatable, CaseIterable {
    /// A bare index is refused outright — only a stable `target_ref` binds.
    /// Assigned to physical-reference-only commands; see `refRequiredOperationIDs`.
    case refRequired
    /// A bare index must be corroborated by an `expected_name` that matches the
    /// LIVE header at that index AND is unique across the live surface.
    case corroborated
    /// The historical unguarded index path. Deprecated — every remaining member
    /// is pinned by census so shrinking the set is a deliberate diff.
    case legacyIndexAllowed
}

enum VerificationPolicy: Sendable, Equatable {
    case none
    case readbackRequired
    case bestEffort
}

enum RetryPolicy: Sendable, Equatable {
    case idempotent
    case beforeWriteBoundaryOnly
    case neverAutomatic
}

enum DeadlineClass: Sendable, Equatable {
    case short
    case medium
    case long
    /// A Saga owns a complete forward/readback/conditional-compensation
    /// lifecycle. Keep each ordinary operation in the 300s long tier, while
    /// allowing the bounded outer lifecycle to contain both directions plus
    /// their independent ownership/readback bookends. #291 measured the
    /// 32-track/38-strip output path crossing both write boundaries but losing
    /// the compensation readback at the former 600s wall.
    case saga

    var seconds: Double {
        switch self {
        case .short: 25
        case .medium: 90
        case .long: 300
        case .saga: 900
        }
    }
}

enum AvailabilityPolicy: Sendable, Equatable {
    case defaultInstall
    case requiresProfile
    case requiresKeyBinding
    case experimental
    case unsupported
}

struct CapabilityID: RawRepresentable, Sendable, Hashable {
    let rawValue: String

    init(rawValue: String) {
        self.rawValue = rawValue
    }
}

struct OperationSpec: Sendable {
    let id: OperationID
    let tool: ToolID
    let command: String
    let mutability: Mutability
    let confirmation: ConfirmationPolicy
    let target: TargetPolicy
    let verification: VerificationPolicy
    let retry: RetryPolicy
    let deadline: DeadlineClass
    let availability: AvailabilityPolicy
    let allowedParams: Set<String>
    let capability: CapabilityID
    /// ADR-003: cache sections a successful run of this operation dirties.
    /// Project lifecycle transitions invalidate every section (the poller's
    /// whole world changed); everything else currently relies on the poller
    /// and targeted post-write updates, declared as an empty set.
    let dirtySections: Set<CacheSectionID>
    /// PRD-007: what this op demands of a bare index. Non-nil for EXACTLY the
    /// target-bearing mutating ops — the only specs with an index path that can
    /// hit the wrong target — and nil everywhere else, because the tier would be
    /// meaningless on an op that has no target to mis-bind. Derived, never
    /// hand-set per row: `indexBinding(for:target:mutability:)` is the one place
    /// the seed set is declared, so a new spec cannot forget the axis.
    /// The census asserts both halves of that invariant.
    let indexBinding: IndexBindingPolicy?

    init(
        id: OperationID,
        tool: ToolID,
        command: String,
        mutability: Mutability,
        confirmation: ConfirmationPolicy,
        target: TargetPolicy,
        verification: VerificationPolicy,
        retry: RetryPolicy,
        deadline: DeadlineClass,
        availability: AvailabilityPolicy,
        allowedParams: Set<String>,
        capability: CapabilityID,
        dirtySections: Set<CacheSectionID> = []
    ) {
        self.indexBinding = OperationRegistry.indexBinding(
            for: id,
            target: target,
            mutability: mutability
        )
        self.id = id
        self.tool = tool
        self.command = command
        self.mutability = mutability
        self.confirmation = confirmation
        self.target = target
        self.verification = verification
        self.retry = retry
        self.deadline = deadline
        self.availability = availability
        self.allowedParams = allowedParams
        self.capability = capability
        self.dirtySections = dirtySections
    }
}

enum OperationRegistry {
    struct ValidationEntry: Sendable {
        let operationID: String
        let tool: String
        let command: String
    }

    private static let allowedOperationIDsByTool: [String: Set<String>] = [
        ToolID.logicTransport.rawValue: [
            "transport.play", "transport.stop", "transport.record", "transport.pause",
            "transport.rewind", "transport.fast_forward", "transport.toggle_cycle",
            "transport.rewind_continuous", "transport.fast_forward_continuous",
            "transport.toggle_metronome", "transport.set_tempo", "transport.goto_position",
            "transport.set_cycle_range", "transport.toggle_count_in", "transport.toggle_autopunch",
        ],
        ToolID.logicMixer.rawValue: [
            "mixer.set_volume", "mixer.set_pan", "mixer.set_master_volume",
            "mixer.insert_plugin", "mixer.remove_plugin", "mixer.bank",
            "mixer.set_output_verified", "mixer.get_output_verified", "mixer.get_input_bus_verified", "mixer.set_input_bus_verified", "mixer.get_send_destination_verified", "mixer.set_send_output_verified", "mixer.get_send_bypass_verified", "mixer.set_send_bypass_verified", "mixer.set_send_level_verified", "mixer.set_send_mode_verified",
            "mixer.ensure_aux_bus_verified", "mixer.remove_aux_bus_verified", "mixer.get_side_chain_verified", "mixer.set_side_chain_verified",
        ],
        ToolID.logicNavigate.rawValue: [
            "navigate.goto_bar", "navigate.goto_marker", "navigate.create_marker",
            "navigate.delete_marker", "navigate.rename_marker", "navigate.zoom_to_fit",
            "navigate.set_zoom", "navigate.toggle_view",
            "navigate.capture_markers",
        ],
        ToolID.logicAudio.rawValue: [
            "audio.analyze_file",
            "audio.analyze_spectrum",
            "audio.recommend_eq",
            "audio.recommend_compressor",
            "audio.compare_spectra",
        ],
        ToolID.logicSystem.rawValue: [
            "system.health", "system.doctor", "system.permissions", "system.refresh_cache",
            "system.list_recent_traces", "system.get_trace", "system.clear_traces",
            "system.export_support_bundle", "system.help", "system.saga_preflight",
            "system.saga_execute", "system.saga_status", "system.saga_cancel",
            "system.setup_arm_key", "system.setup_midi_key_commands", "system.setup_control_surface",
            "system.dialog_state", "system.dialog_respond",
        ],
        ToolID.logicPlugins.rawValue: [
            "plugins.get_inventory", "plugins.get_host_parameter_manifest", "plugins.get_param_verified", "plugins.get_channel_eq_state_verified", "plugins.plan_parameter_changes", "plugins.get_parameters_verified", "plugins.apply_parameters_verified", "plugins.undo_parameters_verified", "plugins.set_param_verified", "plugins.set_eq_band_verified", "plugins.insert_verified", "plugins.set_bypass_verified",
        ],
        ToolID.logicEdit.rawValue: [
            "edit.undo", "edit.redo", "edit.cut", "edit.copy", "edit.paste", "edit.delete",
            "edit.select_all", "edit.split", "edit.join", "edit.quantize", "edit.region_tempo",
            "edit.bounce_in_place", "edit.normalize", "edit.duplicate", "edit.toggle_step_input",
            "edit.move_to_playhead", "edit.rename_region", "edit.create_region", "edit.write_chord", "edit.read_chords",
        ],
        ToolID.logicProject.rawValue: [
            "project.new", "project.open", "project.save", "project.save_as", "project.close",
            "project.bounce", "project.is_running", "project.launch", "project.quit",
            "project.get_regions", "project.export_plan", "project.export_run",
            "project.export_resume", "project.audit", "project.cleanup_plan",
            "project.inspect_session", "project.plan_session_repair", "project.apply_session_repair", "project.cleanup_apply",
            "project.tempo_mode",
            "project.set_tempo_event",
            "project.organize_plan", "project.offline_read", "project.offline_edit",
        ],
        ToolID.logicMidi.rawValue: [
            "midi.send_note", "midi.send_chord", "midi.send_cc", "midi.send_program_change",
            "midi.send_pitch_bend", "midi.send_aftertouch", "midi.send_sysex",
            "midi.play_sequence", "midi.import_file", "midi.list_ports",
            "midi.export_track_midi", "midi.read_track_notes", "midi.read_selected_region_events",
            "midi.read_region_events",
            "midi.transform_region",
            "midi.create_virtual_port", "midi.step_input", "midi.mmc_play", "midi.mmc_stop",
            "midi.mmc_record", "midi.mmc_locate",
        ],
        ToolID.logicTracks.rawValue: [
            "tracks.set_color_verified",
            "tracks.select", "tracks.create_audio", "tracks.create_instrument",
            "tracks.create_drummer", "tracks.create_external_midi", "tracks.delete",
            "tracks.duplicate", "tracks.rename", "tracks.mute", "tracks.solo", "tracks.arm",
            "tracks.arm_only", "tracks.record_sequence", "tracks.sort_verified", "tracks.stack", "tracks.set_automation",
            "tracks.set_instrument", "tracks.list_library", "tracks.scan_library",
            "tracks.resolve_path", "tracks.scan_plugin_presets", "tracks.set_input_monitoring",
        ],
    ]

    private static let allowedCommandsByTool: [String: Set<String>] = [
        ToolID.logicTransport.rawValue: [
            "play", "stop", "record", "pause", "rewind", "fast_forward", "toggle_cycle",
            "rewind_continuous", "fast_forward_continuous",
            "toggle_metronome", "set_tempo", "goto_position", "set_cycle_range", "toggle_count_in",
            "toggle_autopunch",
        ],
        ToolID.logicMixer.rawValue: [
            "set_volume", "set_pan", "set_master_volume", "insert_plugin",
            "remove_plugin", "bank", "set_output_verified", "get_output_verified", "get_input_bus_verified", "set_input_bus_verified", "get_send_destination_verified", "set_send_output_verified", "get_send_bypass_verified", "set_send_bypass_verified", "set_send_level_verified", "set_send_mode_verified",
            "ensure_aux_bus_verified", "remove_aux_bus_verified", "get_side_chain_verified", "set_side_chain_verified",
        ],
        ToolID.logicNavigate.rawValue: [
            "goto_bar", "goto_marker", "create_marker", "delete_marker", "rename_marker",
            "zoom_to_fit", "set_zoom", "toggle_view",
            "capture_markers",
        ],
        ToolID.logicAudio.rawValue: [
            "analyze_file",
            "analyze_spectrum",
            "recommend_eq",
            "recommend_compressor",
            "compare_spectra",
        ],
        ToolID.logicSystem.rawValue: [
            "health", "doctor", "permissions", "refresh_cache", "export_support_bundle", "help",
            "list_recent_traces", "get_trace", "clear_traces",
            "saga_preflight", "saga_execute", "saga_status", "saga_cancel",
            "setup_arm_key", "setup_midi_key_commands", "setup_control_surface",
            "dialog_state", "dialog_respond",
        ],
        ToolID.logicPlugins.rawValue: [
            "get_inventory", "get_host_parameter_manifest", "get_param_verified", "get_channel_eq_state_verified", "plan_parameter_changes", "get_parameters_verified", "apply_parameters_verified", "undo_parameters_verified", "set_param_verified", "set_eq_band_verified", "insert_verified", "set_bypass_verified",
        ],
        ToolID.logicEdit.rawValue: [
            "undo", "redo", "cut", "copy", "paste", "delete", "select_all", "split", "join",
            "quantize", "region_tempo", "bounce_in_place", "normalize", "duplicate", "toggle_step_input",
            "move_to_playhead", "rename_region", "create_region", "write_chord", "read_chords",
        ],
        ToolID.logicProject.rawValue: [
            "new", "open", "save", "save_as", "close", "bounce", "is_running", "launch",
            "quit", "get_regions", "export_plan", "export_run", "export_resume", "audit",
            "cleanup_plan", "inspect_session", "plan_session_repair", "apply_session_repair", "cleanup_apply",
            "tempo_mode",
            "set_tempo_event",
            "organize_plan", "offline_read", "offline_edit",
        ],
        ToolID.logicMidi.rawValue: [
            "send_note", "send_chord", "send_cc", "send_program_change", "send_pitch_bend",
            "send_aftertouch", "send_sysex", "play_sequence", "import_file", "list_ports",
            "export_track_midi", "read_track_notes", "read_selected_region_events",
            "read_region_events",
            "transform_region",
            "create_virtual_port", "step_input", "mmc_play", "mmc_stop", "mmc_record",
            "mmc_locate",
        ],
        ToolID.logicTracks.rawValue: [
            "set_color_verified",
            "select", "create_audio", "create_instrument", "create_drummer",
            "create_external_midi", "delete", "duplicate", "rename", "mute", "solo", "arm",
            "arm_only", "record_sequence", "sort_verified", "stack", "set_automation", "set_instrument", "set_input_monitoring", "list_library",
            "scan_library", "resolve_path", "scan_plugin_presets",
        ],
    ]

    private static let allowedOperationIDs = Set(allowedOperationIDsByTool.values.flatMap { $0 })
    static let registeredToolRawValues = Set(allowedOperationIDsByTool.keys)
    // The saga surfaces (#287) do their OWN strict param validation inside
    // SystemDispatcher and return richer, saga-specific error envelopes
    // (typed error + journal_scope). Routing them through the generic
    // strict-param gate would replace that with a bare invalid_params that
    // drops journal_scope, so they opt out and rely on their own validation.
    static let strictParamValidationOptOuts: Set<OperationID> = [
        .systemSagaPreflight, .systemSagaExecute, .systemSagaStatus, .systemSagaCancel,
    ]
    static let legacyIgnoredParamsByOperation: [OperationID: Set<String>] = [
        .tracksRecordSequence: ["instrument", "instrument_path"],
    ]
    static let dispatcherRejectedParamsByOperation: [OperationID: Set<String>] = [
        // The 0 to 1 scale of earlier versions: refused with the new form.
        .mixerSetVolume: ["value", "volume"],
        .mixerSetMasterVolume: ["value", "volume"],
        .mixerSetSendLevelVerified: ["value", "volume", "level"],
        .mixerEnsureAuxBusVerified: ["value", "volume", "level"],
        .midiPlaySequence: ["channel"],
        .midiSendSysEx: ["port"],
        .midiImportFile: ["port"],
        .midiListPorts: ["port"],
        .midiCreateVirtualPort: ["port"],
        .midiStepInput: ["port"],
        .midiMMCPlay: ["port"],
        .midiMMCStop: ["port"],
        .midiMMCRecord: ["port"],
        .midiMMCLocate: ["port"],
        .tracksRecordSequence: ["port"],
    ]

    /// PRD-007 seed set — the index-keyed ops whose index path is ratcheted to
    /// `.corroborated`.
    ///
    /// DELIBERATELY NOT DERIVED from `ConfirmationPolicy` or any destructiveness
    /// flag: those are orthogonal axes and derivation would be wrong in both
    /// directions. `tracks.delete` is `confirmation: .none` yet is the single
    /// most wrong-target-irreversible op in the registry; `mixer.insert_plugin`
    /// is `.l2` yet is not even target-bearing. Confirmation answers "did the
    /// human mean to do this?"; index binding answers "is this the thing they
    /// meant to do it TO?". A human can confirm an intent perfectly and still
    /// have it land on the wrong track. Hence: an explicit list.
    ///
    /// Membership test = wrong-target irreversibility, not blast radius:
    ///   - tracks.delete        destroys the wrong track outright.
    ///   - tracks.duplicate     mutates topology; wrong-target = phantom copy.
    ///   - tracks.set_instrument replace-class; overwrites the wrong strip's patch.
    ///   - plugins.insert_verified insert-class topology on a trackIndex-keyed target.
    /// Excluded: reversible param writes and state toggles (mixer.set_volume /
    /// set_pan, plugins.set_param_verified, tracks.select / rename / mute / solo
    /// / arm / arm_only / set_automation) — a wrong-target write there is
    /// recoverable, so the ratchet's cost is not yet earned. This deliberate
    /// `.legacyIndexAllowed` residual is the ADR-002 done-bar's recorded,
    /// issue-linked waiver: it is tracked by #401 (not a silent gap), and each
    /// member fails closed on a stale ref and echoes fingerprints. Promoting these
    /// reversible ops to `.corroborated` would contradict this earned-cost rule;
    /// the waiver, not promotion, is the honest classification.
    ///
    /// `mixer.insert_plugin` / `mixer.remove_plugin` stay `.legacyIndexAllowed`: each is the
    /// other's inverse, neither replaces a plug-in, and removal names the plug-in it expects.
    static let corroboratedOperationIDs: Set<OperationID> = [
        .tracksDelete, .tracksDuplicate, .tracksSetInstrument, .pluginsInsertVerified, .tracksSetInputMonitoring,
    ]

    /// The bounded input writer has always required an exact physical Mixer
    /// reference and exposes no index compatibility path. Advertise that actual
    /// contract instead of inheriting misleading legacy-index metadata. Existing
    /// legacy/corroborated commands are unchanged; the target-ref kill switch
    /// continues to refuse this physical-only command rather than invent a fallback.
    static let refRequiredOperationIDs: Set<OperationID> = [
        .tracksSetColorVerified,
        .pluginsApplyParametersVerified, .pluginsUndoParametersVerified,.mixerSetInputBusVerified, .mixerSetSendOutputVerified, .mixerSetSendBypassVerified, .pluginsSetBypassVerified, .mixerSetSendLevelVerified, .mixerSetSendModeVerified, .midiExportTrackMIDI, .midiReadTrackNotes]

    /// The corroboration parameter. NOT `name`: several target-bearing ops
    /// already spend `name` on an operand (`tracks.rename`'s NEW name,
    /// `tracks.select`'s by-name selector), so overloading it would make the
    /// binding proof indistinguishable from the payload.
    static let corroborationParam = "expected_name"

    /// The single source of the index-binding axis. Non-nil exactly for
    /// target-bearing mutating specs (see `OperationSpec.indexBinding`).
    static func indexBinding(
        for operationID: OperationID,
        target: TargetPolicy,
        mutability: Mutability
    ) -> IndexBindingPolicy? {
        guard target == .acceptsStableTarget, mutability == Mutability.`mutating` else {
            return nil
        }
        if refRequiredOperationIDs.contains(operationID) { return .refRequired }
        if corroboratedOperationIDs.contains(operationID) { return .corroborated }
        return .legacyIndexAllowed
    }

    private static func allowedParams(
        for operationID: OperationID,
        target: TargetPolicy = .none,
        mutability: Mutability = Mutability.`mutating`,
        commandSpecific: Set<String>
    ) -> Set<String> {
        var allowed = commandSpecific
            .union(legacyIgnoredParamsByOperation[operationID] ?? [])
        if target == .acceptsStableTarget {
            allowed.insert("target_ref")
            allowed.insert("project_ref")
        }
        // PRD-007: the corroboration param is accepted only where it is
        // meaningful — a `.corroborated` op's index path. Adding it registry-wide
        // would advertise a binding proof that most ops silently ignore.
        if indexBinding(for: operationID, target: target, mutability: mutability) == .corroborated {
            allowed.insert(corroborationParam)
        }
        return allowed
    }

    static let specs: [OperationSpec] = ([
        (.transportPlay, "play", .readbackRequired, .defaultInstall, []),
        (.transportStop, "stop", .readbackRequired, .defaultInstall, []),
        (.transportRecord, "record", .readbackRequired, .defaultInstall, []),
        (.transportPause, "pause", .readbackRequired, .defaultInstall, []),
        (.transportRewind, "rewind", .none, .defaultInstall, []),
        (.transportFastForward, "fast_forward", .none, .defaultInstall, []),
        (.transportRewindContinuous, "rewind_continuous", .none, .defaultInstall, []),
        (.transportFastForwardContinuous, "fast_forward_continuous", .none, .defaultInstall, []),
        (.transportToggleCycle, "toggle_cycle", .none, .defaultInstall, []),
        (.transportToggleMetronome, "toggle_metronome", .readbackRequired, .defaultInstall, []),
        (.transportSetTempo, "set_tempo", .none, .defaultInstall, ["bpm", "tempo"]),
        (.transportGotoPosition, "goto_position", .readbackRequired, .defaultInstall, ["bar", "position"]),
        (.transportSetCycleRange, "set_cycle_range", .none, .unsupported, ["end", "start"]),
        (.transportToggleCountIn, "toggle_count_in", .none, .defaultInstall, []),
        (.transportToggleAutopunch, "toggle_autopunch", .none, .defaultInstall, []),
    ] as [(OperationID, String, VerificationPolicy, AvailabilityPolicy, Set<String>)]).map { entry in
        OperationSpec(
            id: entry.0,
            tool: .logicTransport,
            command: entry.1,
            mutability: Mutability.`mutating`,
            confirmation: .none,
            target: .none,
            verification: entry.2,
            retry: .neverAutomatic,
            deadline: .short,
            availability: entry.3,
            allowedParams: allowedParams(for: entry.0, commandSpecific: entry.4),
            capability: CapabilityID(rawValue: entry.0.rawValue)
        )
    } + ([
        (
            .mixerSetVolume,
            "set_volume",
            .none,
            TargetPolicy.acceptsStableTarget,
            ["index", "level_db", "track"]
        ),
        (.mixerSetPan, "set_pan", .none, .acceptsStableTarget, ["index", "pan", "track", "value"]),
        (.mixerSetMasterVolume, "set_master_volume", .none, .none, ["level_db"]),
        (
            .mixerInsertPlugin,
            "insert_plugin",
            .l2,
            .acceptsStableTarget,
            [
                "channel_configuration", "configuration", "confirmed", "expected_input_bus", "index", "insert", "name",
                "plugin", "plugin_name", "slot", "track", "track_index",
            ]
        ),
        // #1618: insert_plugin's inverse. The slot is named by track, slot and the plug-in
        // expected there; the whole chain is read back.
        (.mixerRemovePlugin, "remove_plugin", .l2, .acceptsStableTarget, ["confirmed", "plugin_name", "slot", "track"]),
        // #862: relative banking on the Mackie Control surface. `direction` and `count` only --
        // no track target, because the operation moves the eight-strip window, not a strip.
        (.mixerBank, "bank", .none, .none, ["count", "direction"]),
        // #291 R2: one strip's output to one exact destination, read back from the same strip.
        // Target-bearing (`target_ref` from logic://tracks or logic://mixer, or `track`), and a
        // reversible write -- the reply carries the observed `before` -- so it joins the
        // `.legacyIndexAllowed` tier with its census entry. `destination` and `expected_current`
        // are `{kind, number|ports}` objects; no localized string is a parameter.
        (
            .mixerSetOutputVerified,
            "set_output_verified",
            .none,
            .acceptsStableTarget,
            ["destination", "expected_current", "index", "track", "inverse_id"]
        ),
        (.mixerGetOutputVerified, "get_output_verified", .none, .acceptsStableTarget, []),
        (.mixerGetInputBusVerified, "get_input_bus_verified", .none, .acceptsStableTarget, []),
        (.mixerSetInputBusVerified, "set_input_bus_verified", .none, .acceptsStableTarget, ["destination", "expected_current", "replace_existing", "inverse_id"]),
        (.mixerSetSendOutputVerified, "set_send_output_verified", .none, .acceptsStableTarget, ["ordinal", "destination", "expected_current", "replace_existing", "allow_create_aux", "inverse_id"]),
        (.mixerGetSendDestinationVerified, "get_send_destination_verified", .none, .acceptsStableTarget, ["ordinal"]),
        (.mixerGetSendBypassVerified, "get_send_bypass_verified", .none, .acceptsStableTarget, ["ordinal"]),
        (.mixerSetSendBypassVerified, "set_send_bypass_verified", .none, .acceptsStableTarget, ["ordinal", "bypassed", "expected_current"]),
        (.mixerSetSendLevelVerified, "set_send_level_verified", .none, .acceptsStableTarget, ["ordinal", "level_db", "expected_current"]),
        (.mixerSetSendModeVerified, "set_send_mode_verified", .none, .acceptsStableTarget, ["ordinal", "mode", "expected_current"]),
        // #967: a track's return, made or reused, and its removal by the receipt of the call that made it.
        (.mixerEnsureAuxBusVerified, "ensure_aux_bus_verified", .none, .acceptsStableTarget, ["track", "via", "bus", "name", "level_db", "output", "confirmed", "allow_create_aux", "idempotency_key", "confirmed_plan_hash"]),
        (.mixerRemoveAuxBusVerified, "remove_aux_bus_verified", .l2, .none, ["receipt", "confirmed"]),
        // #291 R4: the Side Chain pop-up in the header of a plug-in window. The read opens and closes that window,
        // so it is not a read-only operation, like edit.read_chords.
        (.mixerGetSideChainVerified, "get_side_chain_verified", .none, .acceptsStableTarget, ["track", "slot", "plugin_name"]),
        (.mixerSetSideChainVerified, "set_side_chain_verified", .none, .acceptsStableTarget, ["track", "slot", "plugin_name", "source", "expected_current", "inverse_id"]),
    ] as [(OperationID, String, ConfirmationPolicy, TargetPolicy, Set<String>)]).map { entry in
        OperationSpec(
            id: entry.0,
            tool: .logicMixer,
            command: entry.1,
            mutability: [.mixerGetOutputVerified, .mixerGetInputBusVerified, .mixerGetSendDestinationVerified, .mixerGetSendBypassVerified].contains(entry.0) ? .readOnly : Mutability.`mutating`,
            confirmation: entry.2,
            target: entry.3,
            verification: .readbackRequired,
            retry: .neverAutomatic,
            // Compound routing edits retain source renewal, protected peer reads
            // and owned acquisitions. The selected-output path additionally
            // scans and rechecks the complete protected Mixer footprint; #291's
            // 32-track/38-strip run measured 177s before its verified State A.
            deadline: entry.0 == .mixerSetOutputVerified ? .long
                : [.mixerSetInputBusVerified, .mixerSetSendOutputVerified,
                   .mixerSetSendLevelVerified, .mixerSetSendModeVerified, .mixerEnsureAuxBusVerified, .mixerRemoveAuxBusVerified,
                   .mixerGetSideChainVerified, .mixerSetSideChainVerified].contains(entry.0) ? .medium : .short,
            availability: .defaultInstall,
            allowedParams: allowedParams(
                for: entry.0,
                target: entry.3,
                commandSpecific: entry.4
            ),
            capability: CapabilityID(rawValue: entry.0.rawValue)
        )
    } + ([
        (.navigateGotoBar, "goto_bar", .readbackRequired, .defaultInstall, ["bar"]),
        (.navigateGotoMarker, "goto_marker", .readbackRequired, .defaultInstall, ["index", "name"]),
        (.navigateCaptureMarkers, "capture_markers", .readbackRequired, .defaultInstall, []),
        (.navigateCreateMarker, "create_marker", .readbackRequired, .defaultInstall, ["name"]),
        (.navigateDeleteMarker, "delete_marker", .readbackRequired, .defaultInstall, ["index"]),
        (.navigateRenameMarker, "rename_marker", .readbackRequired, .defaultInstall, ["index", "name"]),
        (.navigateZoomToFit, "zoom_to_fit", .readbackRequired, .defaultInstall, []),
        (.navigateSetZoom, "set_zoom", .readbackRequired, .defaultInstall, ["direction", "level", "axis"]),
        (.navigateToggleView, "toggle_view", .none, .defaultInstall, ["view", "visible"]),
    ] as [(OperationID, String, VerificationPolicy, AvailabilityPolicy, Set<String>)]).map { entry in
        OperationSpec(
            id: entry.0,
            tool: .logicNavigate,
            command: entry.1,
            mutability: Mutability.`mutating`,
            confirmation: .none,
            target: .none,
            verification: entry.2,
            retry: .neverAutomatic,
            deadline: .short,
            availability: entry.3,
            allowedParams: allowedParams(for: entry.0, commandSpecific: entry.4),
            capability: CapabilityID(rawValue: entry.0.rawValue)
        )
    } + ([
        (
            .audioAnalyzeFile,
            "analyze_file",
            Mutability.readOnly,
            [
                "expected_channel_count", "expected_duration_seconds", "expected_sample_rate",
                "max_decoded_frames", "max_duration_drift_seconds", "max_input_duration_seconds",
                "max_input_file_size_bytes", "max_peak_dbfs", "max_silence_ratio",
                "maximum_decoded_frames", "maximum_duration_drift_seconds",
                "maximum_input_duration_seconds", "maximum_input_file_size_bytes",
                "maximum_peak_dbfs", "maximum_silence_ratio", "min_duration_seconds",
                "min_file_size_bytes", "minimum_duration_seconds", "minimum_file_size_bytes",
                "near_silence_dbfs", "near_silence_threshold_dbfs", "output_root", "path",
            ]
        ),
        (.audioAnalyzeSpectrum, "analyze_spectrum", Mutability.readOnly, ["path", "target_curve"]),
        (.audioRecommendEQ, "recommend_eq", Mutability.readOnly, ["path", "minimum_level"]),
        (.audioRecommendCompressor, "recommend_compressor", Mutability.readOnly, ["path"]),
        (.audioCompareSpectra, "compare_spectra", Mutability.readOnly, ["before_path", "after_path", "output_root", "comparison_mode"]),
    ] as [(OperationID, String, Mutability, Set<String>)]).map { entry in
        OperationSpec(
            id: entry.0,
            tool: .logicAudio,
            command: entry.1,
            mutability: entry.2,
            confirmation: .none,
            target: .none,
            verification: .none,
            retry: .neverAutomatic,
            deadline: .short,
            availability: .defaultInstall,
            allowedParams: allowedParams(for: entry.0, commandSpecific: entry.3),
            capability: CapabilityID(rawValue: entry.0.rawValue)
        )
    } + ([
        (.systemHealth, "health", Mutability.readOnly, DeadlineClass.short, VerificationPolicy.none, []),
        (.systemDoctor, "doctor", Mutability.readOnly, DeadlineClass.medium, VerificationPolicy.none, ["report"]),
        (.systemPermissions, "permissions", Mutability.readOnly, DeadlineClass.short, VerificationPolicy.none, ["request"]),
        (.systemRefreshCache, "refresh_cache", Mutability.readOnly, DeadlineClass.short, VerificationPolicy.none, []),
        (.systemListRecentTraces, "list_recent_traces", Mutability.readOnly, DeadlineClass.short, VerificationPolicy.none, ["limit"]),
        (.systemGetTrace, "get_trace", Mutability.readOnly, DeadlineClass.short, VerificationPolicy.none, ["trace_id"]),
        // WHY: trace deletion destroys internal evidence, not Logic state, so it stays readOnly and bypasses the Logic-write gate.
        (.systemClearTraces, "clear_traces", Mutability.readOnly, DeadlineClass.short, VerificationPolicy.none, ["confirmed"]),
        (.systemExportSupportBundle, "export_support_bundle", Mutability.`mutating`, DeadlineClass.medium, VerificationPolicy.readbackRequired, ["dir"]),
        (.systemHelp, "help", Mutability.readOnly, DeadlineClass.short, VerificationPolicy.none, ["category"]),
        (.systemSagaPreflight, "saga_preflight", Mutability.readOnly, DeadlineClass.medium, VerificationPolicy.none, ["idempotency_key", "steps"]),
        (.systemSagaExecute, "saga_execute", Mutability.`mutating`, DeadlineClass.saga, VerificationPolicy.readbackRequired, ["idempotency_key", "steps", "confirmed_plan_hash"]),
        (.systemSagaStatus, "saga_status", Mutability.readOnly, DeadlineClass.short, VerificationPolicy.none, ["idempotency_key"]),
        (.systemSagaCancel, "saga_cancel", Mutability.`mutating`, DeadlineClass.short, VerificationPolicy.readbackRequired, ["idempotency_key"]),
        // WHY: a consent-gated one-time Key Commands configuration write (#413); mutating with a long budget (drives the KC GUI + a functional arm-flip verify), consent is the only required param.
        (.systemSetupArmKey, "setup_arm_key", Mutability.`mutating`, DeadlineClass.long, VerificationPolicy.readbackRequired, ["consent"]),
        // WHY: even check mode activates and drives Logic's Key Commands UI; this first public slice is consent-gated, long-running, and preserves its independent readback result without advertising apply support.
        (.systemSetupMIDIKeyCommands, "setup_midi_key_commands", Mutability.`mutating`, DeadlineClass.long, VerificationPolicy.readbackRequired, ["consent", "mode"]),
        // WHY: a consent-gated one-time control-surface install + port binding (#884); mutating with a long budget (drives the Setup window, the Install picker and two port popups, then waits for MCU feedback newer than the drive), consent is the only required param.
        (.systemSetupControlSurface, "setup_control_surface", Mutability.`mutating`, DeadlineClass.long, VerificationPolicy.readbackRequired, ["consent", "surface"]),
        // WHY: #1696 reads the open modal and issues a single-use dialog_ref bound to that AX element.
        (.systemDialogState, "dialog_state", Mutability.readOnly, DeadlineClass.short, VerificationPolicy.none, []),
        // WHY: #1696 presses one button of the dialog a dialog_ref names; refuses a stale ref and any unconfirmed button but the AX cancel button.
        (.systemDialogRespond, "dialog_respond", Mutability.`mutating`, DeadlineClass.short, VerificationPolicy.readbackRequired, ["dialog_ref", "button", "label", "confirm"]),
    ] as [(OperationID, String, Mutability, DeadlineClass, VerificationPolicy, Set<String>)]).map { entry in
        OperationSpec(
            id: entry.0,
            tool: .logicSystem,
            command: entry.1,
            mutability: entry.2,
            confirmation: entry.0 == .systemClearTraces ? .l2 : .none,
            target: .none,
            verification: entry.4,
            retry: .neverAutomatic,
            deadline: entry.3,
            availability: Self.traceOperationIDs.contains(entry.0)
                ? traceAvailability(traceEnabled: traceEnabledAtRegistryBuild)
                : .defaultInstall,
            allowedParams: allowedParams(for: entry.0, commandSpecific: entry.5),
            capability: CapabilityID(rawValue: entry.0.rawValue)
        )
    } + ([
        (
            .pluginsGetInventory,
            "get_inventory",
            Mutability.readOnly,
            DeadlineClass.short,
            VerificationPolicy.none,
            TargetPolicy.acceptsStableTarget,
            ["index", "track", "track_index", "reveal_mixer"]
        ),
        (
            .pluginsGetHostParameterManifest,
            "get_host_parameter_manifest",
            Mutability.readOnly,
            DeadlineClass.medium,
            VerificationPolicy.none,
            TargetPolicy.acceptsStableTarget,
            ["expected_build_fingerprint", "insert", "plugin", "plugin_id", "plugin_name", "track"]
        ),
        (
            .pluginsGetParamVerified,
            "get_param_verified",
            Mutability.readOnly,
            DeadlineClass.medium,
            VerificationPolicy.readbackRequired,
            TargetPolicy.acceptsStableTarget,
            ["insert", "param", "plugin", "plugin_id", "plugin_name", "track", "unit"]
        ),
        (
            .pluginsGetChannelEQStateVerified,
            "get_channel_eq_state_verified",
            Mutability.readOnly,
            DeadlineClass.medium,
            VerificationPolicy.readbackRequired,
            TargetPolicy.acceptsStableTarget,
            ["insert", "plugin", "plugin_id", "plugin_name", "project_expected_path", "track"]
        ),
        (
            .pluginsPlanParameterChanges,
            "plan_parameter_changes",
            Mutability.readOnly,
            DeadlineClass.medium,
            VerificationPolicy.readbackRequired,
            TargetPolicy.acceptsStableTarget,
            ["changes", "insert", "plugin", "plugin_id", "plugin_name", "track"]
        ),
        (
            .pluginsGetParametersVerified, "get_parameters_verified", Mutability.readOnly, DeadlineClass.long,
            VerificationPolicy.readbackRequired, TargetPolicy.acceptsStableTarget, ["compare_to", "insert"]
        ),
        (
            .pluginsApplyParametersVerified, "apply_parameters_verified", Mutability.`mutating`, DeadlineClass.long,
            VerificationPolicy.readbackRequired, TargetPolicy.acceptsStableTarget,
            ["changes", "confirmed", "idempotency_key", "insert", "recommendation", "reset"]
        ),
        (
            .pluginsUndoParametersVerified, "undo_parameters_verified", Mutability.`mutating`, DeadlineClass.long,
            VerificationPolicy.readbackRequired, TargetPolicy.acceptsStableTarget, ["idempotency_key", "insert"]
        ),
        (
            .pluginsSetParamVerified,
            "set_param_verified",
            Mutability.`mutating`,
            DeadlineClass.medium,
            VerificationPolicy.readbackRequired,
            TargetPolicy.acceptsStableTarget,
            [
                "insert", "mode", "param", "plugin", "plugin_id", "plugin_name",
                "project_expected_path", "track", "unit", "value",
            ]
        ),
        (
            .pluginsSetEQBandVerified,
            "set_eq_band_verified",
            Mutability.`mutating`,
            DeadlineClass.medium,
            VerificationPolicy.readbackRequired,
            TargetPolicy.acceptsStableTarget,
            [
                "band", "insert", "mode", "parameter", "project_expected_path",
                "track", "unit", "value",
            ]
        ),
        (
            .pluginsInsertVerified,
            "insert_verified",
            Mutability.`mutating`,
            DeadlineClass.medium,
            VerificationPolicy.readbackRequired,
            TargetPolicy.acceptsStableTarget,
            [
                "insert", "mode", "plugin", "plugin_id", "plugin_name", "project_expected_path",
                "slot", "track",
            ]
        ),
        (
            .pluginsSetBypassVerified,
            "set_bypass_verified",
            Mutability.`mutating`,
            DeadlineClass.medium,
            VerificationPolicy.readbackRequired,
            TargetPolicy.acceptsStableTarget,
            ["slot", "bypassed"]
        ),
    ] as [(OperationID, String, Mutability, DeadlineClass, VerificationPolicy, TargetPolicy, Set<String>)]).map { entry in
        OperationSpec(
            id: entry.0,
            tool: .logicPlugins,
            command: entry.1,
            mutability: entry.2,
            confirmation: entry.0 == .pluginsApplyParametersVerified ? .l2 : .none,
            target: entry.5,
            verification: entry.4,
            retry: .neverAutomatic,
            deadline: entry.3,
            availability: .defaultInstall,
            allowedParams: allowedParams(
                for: entry.0,
                target: entry.5,
                mutability: entry.2,
                commandSpecific: entry.6
            ),
            capability: CapabilityID(rawValue: entry.0.rawValue)
        )
    } + ([
        (.editUndo, "undo", AvailabilityPolicy.defaultInstall, VerificationPolicy.none, []),
        (.editRedo, "redo", .defaultInstall, .none, []),
        (.editCut, "cut", .defaultInstall, .none, []),
        (.editCopy, "copy", .defaultInstall, .none, []),
        (.editPaste, "paste", .defaultInstall, .none, []),
        (.editDelete, "delete", .defaultInstall, .none, []),
        (.editSelectAll, "select_all", .defaultInstall, .none, []),
        (.editSplit, "split", .defaultInstall, .none, []),
        (.editJoin, "join", .defaultInstall, .none, []),
        (.editRegionTempo, "region_tempo", .defaultInstall, .readbackRequired, ["confirmed", "delete_flex_markers", "flex", "smart_tempo"]),
        (.editQuantize, "quantize", .defaultInstall, .none, ["grid", "value"]),
        (.editBounceInPlace, "bounce_in_place", .defaultInstall, .none, []),
        (.editNormalize, "normalize", .defaultInstall, .none, []),
        (.editDuplicate, "duplicate", .defaultInstall, .readbackRequired, ["scope"]),
        (.editToggleStepInput, "toggle_step_input", .defaultInstall, .none, []),
        // #575: implemented since v3.1.3 and reachable from nothing until now. Verification is
        // required because the channel actually performs it — it re-reads the selected region and
        // the playhead after the menu click and refuses State A unless the SAME region landed
        // there.
        (.editMoveToPlayhead, "move_to_playhead", .defaultInstall, .readbackRequired, []),
        // #1588: names the region by (track, start_bar, current_name) and reads the new name back.
        (.editRenameRegion, "rename_region", .defaultInstall, .readbackRequired, ["track", "start_bar", "current_name", "name", "replace_existing"]),
        // #1588: an empty MIDI region through the track's shortcut menu, read back from the Tracks area.
        (.editCreateRegion, "create_region", .defaultInstall, .readbackRequired, ["track", "track_name", "start_bar", "name"]),
        // #1588: one chord on the global Chord Track at a bar, read back from the Chord Track.
        (.editWriteChord, "write_chord", .defaultInstall, .readbackRequired, ["bar", "beat", "root", "quality", "extensions", "bass", "replace_existing"]),
        // Mutating only in that it shows a hidden Chord Track for the read and hides it again.
        (.editReadChords, "read_chords", .defaultInstall, .readbackRequired, []),
    ] as [(OperationID, String, AvailabilityPolicy, VerificationPolicy, Set<String>)]).map { entry in
        OperationSpec(
            id: entry.0,
            tool: .logicEdit,
            command: entry.1,
            mutability: Mutability.`mutating`,
            confirmation: .none,
            target: .none,
            verification: entry.3,
            retry: .neverAutomatic,
            deadline: .short,
            availability: entry.2,
            allowedParams: allowedParams(for: entry.0, commandSpecific: entry.4),
            capability: CapabilityID(rawValue: entry.0.rawValue)
        )
    } + ([
        (.projectNew, "new", Mutability.`mutating`, ConfirmationPolicy.l1, VerificationPolicy.readbackRequired, DeadlineClass.medium, []),
        (.projectOpen, "open", Mutability.`mutating`, ConfirmationPolicy.l2, VerificationPolicy.readbackRequired, DeadlineClass.long, ["confirmed", "path"]),
        (.projectSave, "save", Mutability.`mutating`, ConfirmationPolicy.l1, VerificationPolicy.readbackRequired, DeadlineClass.medium, ["path", "project_ref"]),
        (.projectSaveAs, "save_as", Mutability.`mutating`, ConfirmationPolicy.l2, VerificationPolicy.readbackRequired, DeadlineClass.long, ["confirmed", "path"]),
        (.projectClose, "close", Mutability.`mutating`, ConfirmationPolicy.l3, VerificationPolicy.readbackRequired, DeadlineClass.medium, ["confirmed", "path", "project_ref", "saving"]),
        (.projectBounce, "bounce", Mutability.`mutating`, ConfirmationPolicy.none, VerificationPolicy.readbackRequired, DeadlineClass.long, ProjectBounce.allowedParams),
        (.projectIsRunning, "is_running", Mutability.readOnly, ConfirmationPolicy.none, VerificationPolicy.none, DeadlineClass.short, []),
        (.projectLaunch, "launch", Mutability.`mutating`, ConfirmationPolicy.l1, VerificationPolicy.readbackRequired, DeadlineClass.short, []),
        (.projectQuit, "quit", Mutability.`mutating`, ConfirmationPolicy.l3, VerificationPolicy.readbackRequired, DeadlineClass.medium, ["confirmed", "saving"]),
        (.projectGetRegions, "get_regions", Mutability.readOnly, ConfirmationPolicy.none, VerificationPolicy.none, DeadlineClass.short, []),
        (
            .projectExportPlan,
            "export_plan",
            Mutability.readOnly,
            ConfirmationPolicy.none,
            VerificationPolicy.none,
            DeadlineClass.short,
            [
                "artifact", "artifacts", "bit_depth", "collision_policy", "kind", "naming_policy",
                "outputRoot", "output_root", "path", "project", "projects", "range", "sample_rate",
            ]
        ),
        (
            .projectExportRun,
            "export_run",
            Mutability.`mutating`,
            ConfirmationPolicy.l2,
            VerificationPolicy.readbackRequired,
            DeadlineClass.long,
            [
                "artifact", "artifacts", "bit_depth", "collision_policy", "confirmed", "kind", "naming_policy",
                "outputRoot", "output_root", "path", "project", "projects", "range", "sample_rate",
            ]
        ),
        (
            .projectExportResume,
            "export_resume",
            Mutability.`mutating`,
            ConfirmationPolicy.l2,
            VerificationPolicy.readbackRequired,
            DeadlineClass.long,
            [
                "artifact", "artifacts", "bit_depth", "collision_policy", "confirmed", "kind", "naming_policy",
                "outputRoot", "output_root", "path", "project", "projects", "range", "sample_rate",
            ]
        ),
        (.projectAudit, "audit", Mutability.readOnly, ConfirmationPolicy.none, VerificationPolicy.none, DeadlineClass.short, []),
        (.projectCleanupPlan, "cleanup_plan", Mutability.readOnly, ConfirmationPolicy.none, VerificationPolicy.none, DeadlineClass.short, []),
        (
            .projectInspectSession,
            "inspect_session",
            Mutability.readOnly,
            ConfirmationPolicy.none,
            VerificationPolicy.none,
            // A routing observation may read several owned menus and restore their UI.
            DeadlineClass.medium,
            ["allow_ui_navigation", "domains", "project_ref", "scope", "snapshot_id"]
        ),
        // #1688: dry-run organize plan over a retained inspect_session capture; writes nothing.
        (.projectOrganizePlan, "organize_plan", Mutability.readOnly, ConfirmationPolicy.none, VerificationPolicy.none, DeadlineClass.medium, ["snapshot_id", "capture_current", "detail", "exclude", "group_colors", "group_order", "overrides", "path", "order", "stack_type", "steps"]),
        (.projectPlanSessionRepair, "plan_session_repair", Mutability.readOnly, ConfirmationPolicy.none, VerificationPolicy.none, DeadlineClass.short, ["snapshot_id", "policy", "names", "plan_id", "digest", "on_ambiguity", "allow_create_aux", "allow_stack_membership_change", "allow_replace_send"]),
        (.projectApplySessionRepair, "apply_session_repair", Mutability.`mutating`, ConfirmationPolicy.l1,
            VerificationPolicy.readbackRequired, DeadlineClass.saga, ["plan_id", "digest", "confirmed", "idempotency_key"]),
        (
            .projectCleanupApply,
            "cleanup_apply",
            Mutability.`mutating`,
            ConfirmationPolicy.l1,
            VerificationPolicy.readbackRequired,
            DeadlineClass.medium,
            ["confirmed", "name", "names", "new_name", "stepId", "step_id"]
        ),
        (.projectTempoMode, "tempo_mode", Mutability.`mutating`, ConfirmationPolicy.l1,
            VerificationPolicy.readbackRequired, DeadlineClass.long, ["confirmed", "mode"]),
        (.projectSetTempoEvent, "set_tempo_event", Mutability.`mutating`, ConfirmationPolicy.l1,
            VerificationPolicy.readbackRequired, DeadlineClass.long, ["bpm", "confirmed", "events", "generation", "path", "position"]),
        // #1906 phase 3: read and edit a closed project's file; an edit is proven by two Logic
        // open/save round trips before it reports success.
        (.projectOfflineRead, "offline_read", Mutability.readOnly, ConfirmationPolicy.none, VerificationPolicy.none, DeadlineClass.short, ["midi_destination", "midi_region", "path"]),
        (.projectOfflineEdit, "offline_edit", Mutability.`mutating`, ConfirmationPolicy.l1,
            VerificationPolicy.readbackRequired, DeadlineClass.long, ["confirmed", "destination", "edits", "mode", "organize_plan", "owned", "repair_plan", "source"]),
    ] as [(OperationID, String, Mutability, ConfirmationPolicy, VerificationPolicy, DeadlineClass, Set<String>)]).map { entry in
        OperationSpec(
            id: entry.0,
            tool: .logicProject,
            command: entry.1,
            mutability: entry.2,
            confirmation: entry.3,
            target: .none,
            verification: entry.4,
            retry: .neverAutomatic,
            deadline: entry.5,
            availability: .defaultInstall,
            allowedParams: allowedParams(for: entry.0, commandSpecific: entry.6),
            capability: CapabilityID(rawValue: entry.0.rawValue),
            dirtySections: projectDirtySections(for: entry.1)
        )
    } + ([
        (.midiSendNote, "send_note", Mutability.`mutating`, DeadlineClass.medium, VerificationPolicy.none, ["channel", "duration_ms", "note", "port", "velocity"]),
        (.midiSendChord, "send_chord", Mutability.`mutating`, DeadlineClass.medium, VerificationPolicy.none, ["channel", "duration_ms", "notes", "port", "velocity"]),
        (.midiSendCC, "send_cc", Mutability.`mutating`, DeadlineClass.short, VerificationPolicy.none, ["channel", "controller", "port", "value"]),
        (.midiSendProgramChange, "send_program_change", Mutability.`mutating`, DeadlineClass.short, VerificationPolicy.none, ["channel", "port", "program"]),
        (.midiSendPitchBend, "send_pitch_bend", Mutability.`mutating`, DeadlineClass.short, VerificationPolicy.none, ["channel", "port", "signed_value", "value"]),
        (.midiSendAftertouch, "send_aftertouch", Mutability.`mutating`, DeadlineClass.short, VerificationPolicy.none, ["channel", "port", "value"]),
        (.midiSendSysEx, "send_sysex", Mutability.`mutating`, DeadlineClass.short, VerificationPolicy.none, ["bytes", "data"]),
        (.midiPlaySequence, "play_sequence", Mutability.`mutating`, DeadlineClass.medium, VerificationPolicy.none, ["notes", "port"]),
        (.midiImportFile, "import_file", Mutability.`mutating`, DeadlineClass.long, VerificationPolicy.readbackRequired, ["path"]),
        (.midiExportTrackMIDI, "export_track_midi", Mutability.`mutating`, DeadlineClass.long, VerificationPolicy.readbackRequired, ["project_ref", "target_ref", "path", "allow_temporary_track_rename"]),
        (.midiReadTrackNotes, "read_track_notes", Mutability.`mutating`, DeadlineClass.long, VerificationPolicy.readbackRequired, ["project_ref", "target_ref", "allow_temporary_track_rename"]),
        (.midiReadSelectedRegionEvents, "read_selected_region_events", Mutability.readOnly, DeadlineClass.medium, VerificationPolicy.none, []),
        (.midiReadRegionEvents, "read_region_events", Mutability.readOnly, DeadlineClass.medium, VerificationPolicy.none, ["region_ref", "sequence_ref"]),
        (.midiTransformRegion, "transform_region", Mutability.`mutating`, DeadlineClass.long, VerificationPolicy.readbackRequired, ["action", "region_ref", "velocity", "semitones", "scale_percent", "pivot", "plan_ref", "save_project"]),
        (.midiListPorts, "list_ports", Mutability.readOnly, DeadlineClass.short, VerificationPolicy.none, []),
        (.midiCreateVirtualPort, "create_virtual_port", Mutability.`mutating`, DeadlineClass.short, VerificationPolicy.none, ["name"]),
        (.midiStepInput, "step_input", Mutability.`mutating`, DeadlineClass.short, VerificationPolicy.none, ["duration", "note"]),
        (.midiMMCPlay, "mmc_play", Mutability.`mutating`, DeadlineClass.short, VerificationPolicy.none, []),
        (.midiMMCStop, "mmc_stop", Mutability.`mutating`, DeadlineClass.short, VerificationPolicy.none, []),
        (.midiMMCRecord, "mmc_record", Mutability.`mutating`, DeadlineClass.short, VerificationPolicy.none, []),
        (.midiMMCLocate, "mmc_locate", Mutability.`mutating`, DeadlineClass.short, VerificationPolicy.bestEffort, ["bar", "time"]),
    ] as [(OperationID, String, Mutability, DeadlineClass, VerificationPolicy, Set<String>)]).map { entry in
        let target: TargetPolicy = (entry.0 == .midiExportTrackMIDI || entry.0 == .midiReadTrackNotes) ? .acceptsStableTarget : .none
        return OperationSpec(
            id: entry.0,
            tool: .logicMidi,
            command: entry.1,
            mutability: entry.2,
            confirmation: .none,
            target: target,
            verification: entry.4,
            retry: .neverAutomatic,
            deadline: entry.3,
            availability: .defaultInstall,
            allowedParams: allowedParams(for: entry.0, target: target, commandSpecific: entry.5),
            capability: CapabilityID(rawValue: entry.0.rawValue)
        )
    } + ([
        (
            .tracksSelect,
            "select",
            Mutability.`mutating`,
            DeadlineClass.short,
            VerificationPolicy.readbackRequired,
            TargetPolicy.acceptsStableTarget,
            ["index", "name", "track"]
        ),
        (.tracksSetColorVerified, "set_color_verified", Mutability.`mutating`, DeadlineClass.medium, VerificationPolicy.readbackRequired, TargetPolicy.acceptsStableTarget, ["color", "expected_before", "confirmed", "save", "colors"]),
        (.tracksCreateAudio, "create_audio", Mutability.`mutating`, DeadlineClass.short, VerificationPolicy.readbackRequired, TargetPolicy.none, []),
        (.tracksCreateInstrument, "create_instrument", Mutability.`mutating`, DeadlineClass.short, VerificationPolicy.readbackRequired, TargetPolicy.none, []),
        (.tracksCreateDrummer, "create_drummer", Mutability.`mutating`, DeadlineClass.short, VerificationPolicy.readbackRequired, TargetPolicy.none, []),
        (.tracksCreateExternalMIDI, "create_external_midi", Mutability.`mutating`, DeadlineClass.short, VerificationPolicy.readbackRequired, TargetPolicy.none, []),
        (.tracksDelete, "delete", Mutability.`mutating`, DeadlineClass.short, VerificationPolicy.readbackRequired, TargetPolicy.acceptsStableTarget, ["index", "track"]),
        (.tracksDuplicate, "duplicate", Mutability.`mutating`, DeadlineClass.short, VerificationPolicy.none, TargetPolicy.acceptsStableTarget, ["index", "track"]),
        (.tracksRename, "rename", Mutability.`mutating`, DeadlineClass.short, VerificationPolicy.readbackRequired, TargetPolicy.acceptsStableTarget, ["index", "name", "track"]),
        (.tracksMute, "mute", Mutability.`mutating`, DeadlineClass.short, VerificationPolicy.readbackRequired, TargetPolicy.acceptsStableTarget, ["enabled", "index", "track"]),
        (.tracksSolo, "solo", Mutability.`mutating`, DeadlineClass.short, VerificationPolicy.readbackRequired, TargetPolicy.acceptsStableTarget, ["enabled", "index", "track"]),
        (.tracksArm, "arm", Mutability.`mutating`, DeadlineClass.short, VerificationPolicy.readbackRequired, TargetPolicy.acceptsStableTarget, ["enabled", "index", "track"]),
        (.tracksArmOnly, "arm_only", Mutability.`mutating`, DeadlineClass.short, VerificationPolicy.readbackRequired, TargetPolicy.acceptsStableTarget, ["index", "track"]),
        (.tracksRecordSequence, "record_sequence", Mutability.`mutating`, DeadlineClass.long, VerificationPolicy.readbackRequired, TargetPolicy.none, ["bar", "notes", "target_expected_name", "target_track", "tempo"]),
        // #448: the menu action globally reorders the arrange rail. It is
        // structural rather than target-indexed, so it needs explicit L2
        // confirmation but accepts no track target reference.
        (.tracksSortVerified, "sort_verified", Mutability.`mutating`, DeadlineClass.medium, VerificationPolicy.readbackRequired, TargetPolicy.none, ["confirmed", "criterion", "expected_order"]),
        // #1687: one command, three actions; `read` toggles a stack's disclosure and restores it.
        (.tracksStack, "stack", Mutability.`mutating`, DeadlineClass.medium, VerificationPolicy.readbackRequired, TargetPolicy.none, ["action", "indices", "kind", "stack_index", "after_index", "confirmed", "save", "name"]),
        (.tracksSetAutomation, "set_automation", Mutability.`mutating`, DeadlineClass.short, VerificationPolicy.readbackRequired, TargetPolicy.acceptsStableTarget, ["index", "mode", "track"]),
        (.tracksSetInstrument, "set_instrument", Mutability.`mutating`, DeadlineClass.medium, VerificationPolicy.readbackRequired, TargetPolicy.acceptsStableTarget, ["category", "index", "path", "preset"]),
        (.tracksSetInputMonitoring, "set_input_monitoring", Mutability.`mutating`, DeadlineClass.short, VerificationPolicy.readbackRequired, TargetPolicy.acceptsStableTarget, ["enabled", "expected_name", "index", "track"]),
        (.tracksListLibrary, "list_library", Mutability.readOnly, DeadlineClass.long, VerificationPolicy.none, TargetPolicy.none, ["mode"]),
        (.tracksScanLibrary, "scan_library", Mutability.readOnly, DeadlineClass.long, VerificationPolicy.none, TargetPolicy.none, ["mode"]),
        (.tracksResolvePath, "resolve_path", Mutability.readOnly, DeadlineClass.short, VerificationPolicy.none, TargetPolicy.none, ["path"]),
        (.tracksScanPluginPresets, "scan_plugin_presets", Mutability.readOnly, DeadlineClass.long, VerificationPolicy.none, TargetPolicy.none, ["mode", "plugin", "submenuOpenDelayMs"]),
    ] as [(OperationID, String, Mutability, DeadlineClass, VerificationPolicy, TargetPolicy, Set<String>)]).map { entry in
        OperationSpec(
            id: entry.0,
            tool: .logicTracks,
            command: entry.1,
            mutability: entry.2,
            confirmation: entry.0 == .tracksSortVerified || entry.0 == .tracksSetColorVerified ? .l2 : .none,
            target: entry.5,
            verification: entry.4,
            retry: .neverAutomatic,
            deadline: entry.3,
            availability: .defaultInstall,
            allowedParams: allowedParams(
                for: entry.0,
                target: entry.5,
                mutability: entry.2,
                commandSpecific: entry.6
            ),
            capability: CapabilityID(rawValue: entry.0.rawValue)
        )
    }

    /// ADR-003/PRD-002: the registry is the single source of a tool's command
    /// set — dispatchers derive their handled-command sets from here instead
    /// of hand-maintaining parallel lists that can drift from the specs.
    /// Executable dispatch truth (every command reaches a real switch case)
    /// is proven separately by the dispatch census test.
    static func commands(for tool: ToolID) -> Set<String> {
        Set(specs.filter { $0.tool == tool }.map(\.command))
    }

    /// PRD-014: the three trace operations are flag-gated at runtime, so
    /// their advertised availability is GENERATED from the feature policy —
    /// `defaultInstall` only when tracing is actually on for this process
    /// (the flag is environment-derived and process-constant), otherwise
    /// `experimental`. A hardcoded `defaultInstall` contradicted the catalog.
    static let traceOperationIDs: Set<OperationID> = [
        .systemListRecentTraces, .systemGetTrace, .systemClearTraces,
    ]

    /// The flag value the registry actually consulted when the static specs
    /// were built (environment-derived, process-constant in production; in
    /// tests the first registry access decides it). Exposed so the derivation
    /// can be asserted self-consistently regardless of test ordering.
    static let traceEnabledAtRegistryBuild = FeatureFlags.adr005OperationTrace

    static func traceAvailability(traceEnabled: Bool) -> AvailabilityPolicy {
        traceEnabled ? .defaultInstall : .experimental
    }

    /// Lifecycle transitions swap the whole open-project world; the project
    /// dispatcher's invalidate-on-success derives from this declaration.
    /// Typed helper (not inline) to keep the large `specs` literal within the
    /// type-checker's budget.
    private static func projectDirtySections(for command: String) -> Set<CacheSectionID> {
        switch command {
        case "new", "open", "save_as", "close":
            return Set(CacheSectionID.allCases)
        default:
            return []
        }
    }

    static func spec(tool: String, command: String) -> OperationSpec? {
        specs.first { $0.tool.rawValue == tool && $0.command == command }
    }

    static func mutatingCommands(tool: ToolID) -> Set<String> {
        Set(specs.filter { $0.tool == tool && $0.mutability == Mutability.`mutating` }.map(\.command))
    }

    static func deadlineSeconds(tool: String, command: String) -> Double? {
        spec(tool: tool, command: command)?.deadline.seconds
    }

    static func validationErrors(for candidateSpecs: [OperationSpec] = specs) -> [String] {
        validationErrors(for: candidateSpecs.map {
            ValidationEntry(operationID: $0.id.rawValue, tool: $0.tool.rawValue, command: $0.command)
        })
    }

    static func validationErrors(for entries: [ValidationEntry]) -> [String] {
        var errors: [String] = []

        if entries.count != allowedOperationIDs.count {
            errors.append("entry count: expected \(allowedOperationIDs.count), got \(entries.count)")
        }

        let duplicateIDs = Dictionary(grouping: entries.map(\.operationID), by: { $0 })
            .filter { $0.value.count > 1 }
            .keys.sorted()
        if !duplicateIDs.isEmpty {
            errors.append("duplicate operation IDs: \(duplicateIDs.joined(separator: ", "))")
        }

        let duplicateCommands = Dictionary(grouping: entries.map { "\($0.tool):\($0.command)" }, by: { $0 })
            .filter { $0.value.count > 1 }
            .keys.sorted()
        if !duplicateCommands.isEmpty {
            errors.append("duplicate commands: \(duplicateCommands.joined(separator: ", "))")
        }

        let actualIDs = Set(entries.map(\.operationID))
        let missingIDs = allowedOperationIDs.subtracting(actualIDs).sorted()
        if !missingIDs.isEmpty {
            errors.append("missing operation IDs: \(missingIDs.joined(separator: ", "))")
        }
        let unexpectedIDs = actualIDs.subtracting(allowedOperationIDs).sorted()
        if !unexpectedIDs.isEmpty {
            errors.append("unexpected operation IDs: \(unexpectedIDs.joined(separator: ", "))")
        }

        for tool in allowedCommandsByTool.keys.sorted() {
            let toolEntries = entries.filter { $0.tool == tool }
            let actualCommands = Set(toolEntries.map(\.command))
            let allowedCommands = allowedCommandsByTool[tool] ?? []
            let missingCommands = allowedCommands.subtracting(actualCommands).sorted()
            if !missingCommands.isEmpty {
                errors.append("missing commands: \(missingCommands.joined(separator: ", "))")
            }
            let unexpectedCommands = actualCommands.subtracting(allowedCommands).sorted()
            if !unexpectedCommands.isEmpty {
                errors.append("unexpected commands: \(unexpectedCommands.joined(separator: ", "))")
            }
        }

        let expectedTools = allowedOperationIDsByTool.reduce(into: [String: String]()) { result, entry in
            for operationID in entry.value {
                result[operationID] = entry.key
            }
        }
        let incorrectTools = entries
            .filter { entry in
                guard let expectedTool = expectedTools[entry.operationID] else {
                    return !allowedOperationIDsByTool.keys.contains(entry.tool)
                }
                return entry.tool != expectedTool
            }
            .map { "\($0.command)=\($0.tool)" }
            .sorted()
        if !incorrectTools.isEmpty {
            errors.append("incorrect tools: \(incorrectTools.joined(separator: ", "))")
        }

        let operationPrefixes = [
            ToolID.logicTransport.rawValue: "transport",
            ToolID.logicMixer.rawValue: "mixer",
            ToolID.logicNavigate.rawValue: "navigate",
            ToolID.logicAudio.rawValue: "audio",
            ToolID.logicSystem.rawValue: "system",
            ToolID.logicPlugins.rawValue: "plugins",
            ToolID.logicEdit.rawValue: "edit",
            ToolID.logicProject.rawValue: "project",
            ToolID.logicMidi.rawValue: "midi",
            ToolID.logicTracks.rawValue: "tracks",
        ]
        let mismatches = entries
            .filter { entry in
                guard let prefix = operationPrefixes[entry.tool] else { return true }
                return entry.operationID != "\(prefix).\(entry.command)"
            }
            .map { "\($0.operationID)=\($0.command)" }
            .sorted()
        if !mismatches.isEmpty {
            errors.append("ID/command mismatches: \(mismatches.joined(separator: ", "))")
        }

        return errors
    }
}
