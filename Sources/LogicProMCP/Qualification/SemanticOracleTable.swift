import Foundation

// #373 Phase A — the oracle table.
//
// Every entry was derived by reading the operation's dispatcher handler and
// pinning what that handler ACTUALLY emits. Comments cite the handler so a
// future shape change is reconciled here rather than silently passing.
//
// Census invariant (meta-tested): the table's keys are exactly the registry's
// read-only specs whose availability is not `.unsupported`, minus
// `system.health` which keeps its bespoke full-payload equality validator.
//
// ── KNOWN GAPS (Phase A ships with these open; carried as Phase B debt) ──────
//
// 1. FIXTURE↔HANDLER DRIFT HAS NO AUTOMATIC GUARD. Every oracle here was
//    derived by READING its dispatcher, and the payloads in
//    SemanticOracleFixtures were hand-written to match. Nothing mechanically
//    binds the two: if a handler changes a key tomorrow, the fixture keeps the
//    old shape, the oracle keeps passing the stale fixture, and CI stays green
//    while the live surface has drifted. Phase B should close this by emitting
//    golden samples from the handlers' own encode paths, or by landing the
//    live-run drift catcher. Until then, treat green fixtures as evidence the
//    ORACLE LOGIC works — not as evidence the shapes are current.
//
// 2. SIX READ-ONLY OPERATIONS ARE SHORT OF `passed`, AND NOT FOR THE REASON THIS
//    NOTE USED TO GIVE. It said six operations could not reach `passed` for want
//    of probe parameters and prescribed supplying them. They have had them for
//    some time -- `probeParams` hands `tracks.resolve_path`, `audio.analyze_file`,
//    `project.export_plan`, `plugins.get_inventory` and `system.saga_status`
//    qualifying values -- so the note prescribed work already done, and nobody
//    could tell because no run printed the names. It does now
//    (`read-only short of passed` in QualificationRunnerTests).
//
//    Measured 2026-08-24, one-track project open, 6 of 23 read-only short:
//
//      audio.analyze_spectrum      gated behind LOGIC_MCP_ADR012_SPECTRAL_EQ=1 (#300)
//      audio.recommend_eq          same flag
//      tracks.list_library         library surface
//      tracks.scan_plugin_presets  library surface
//      tracks.resolve_path         deterministic MISS by design; the HIT branch
//                                  needs a fixture library, not a different string
//      system.clear_traces         deliberate `confirmed:false`; reaching its
//                                  success path would destroy diagnostic evidence
//
//    Only two of these overlap the six the old note named. Two are a qualification
//    decision on #300 rather than qualification work, and two are deliberate and
//    should stay short. That leaves the library surface as the real Phase-A
//    remainder.
//
//    Coverage also moves with fixture state: the same binary scored
//    `passed=15` with no document open and `passed=17` with a one-track project.
//    A coverage number quoted without its fixture state is not reproducible.
//
// 3. THREE MORE ARE ENVIRONMENT-CONDITIONAL live: project.get_regions,
//    tracks.list_library and tracks.scan_plugin_presets need Logic running with
//    (respectively) an arrange viewport, an open Library panel, and a focused
//    plugin window.
//
// 4. midi.list_ports' cross-check is a SAME-HANDLER ECHO, not an independent
//    readback — see its oracle's reason. No independent MIDI probe exists yet.

enum SemanticOracleTable {
    /// `system.health` is excluded: it has a bespoke validator that compares the
    /// entire typed `HealthResult` against the independent readback — a
    /// stronger check than any constraint list, and the only op whose readback
    /// resource returns the identical payload by construction.
    static let bespokeOperationIDs: Set<OperationID> = [.systemHealth]

    /// The read-only surface this table must FULLY cover, derived from the
    /// registry (the registry is truth — never a hand-maintained name list).
    /// Phase A/B0 invariant, unchanged: every read-only spec here has an oracle.
    static var coveredSpecIDs: Set<OperationID> {
        Set(
            OperationRegistry.specs
                .filter { $0.mutability == .readOnly && $0.availability != .unsupported }
                .map(\.id)
        )
        .subtracting(bespokeOperationIDs)
    }

    // ── #373 Phase B1 — DUAL census (generalize the census FIRST) ────────────
    //
    // Phase A/B0 covered ONLY the read-only surface, and the census pinned it
    // exactly: every read-only spec had an oracle, and every oracle mapped back
    // to a read-only spec. B1 begins the MUTATING surface, so a read-only-only
    // census can no longer be sound — a mutating oracle has no read-only spec to
    // map back to. The census is therefore generalized to two axes with DELIBER-
    // ATELY DIFFERENT completeness contracts:
    //
    //   * read-only  — FULLY covered (all 22; `coveredSpecIDs`), unchanged.
    //   * mutating   — covered INCREMENTALLY. B1 lands the verified-write oracles
    //                  below; B2/B3 add the rest. Full 51-op mutating coverage is
    //                  NOT required yet, so the census must not demand it.
    //
    // Soundness is kept by pinning the mutating increment EXACTLY
    // (`phaseB1MutatingOperationIDs`) and by proving every id in it is a real
    // `.mutating`, non-`.unsupported` registry spec — a read-only id or a typo
    // cannot masquerade as mutating coverage, and the read-only 22 stay pinned.

    /// The mutating operations B1 covers with a verified-write (State A) oracle.
    /// Each was derived by READING its dispatcher/channel handler and pinning
    /// what its `encodeStateA` / `encodeV2StateA` envelope actually emits (cited
    /// per oracle below). NOT the whole mutating surface — an explicit increment.
    static let phaseB1MutatingOperationIDs: Set<OperationID> = [
        .mixerSetVolume, .mixerSetPan, .mixerSetMasterVolume,
        .tracksSelect, .tracksRename, .tracksMute, .tracksSolo, .tracksArm,
        .tracksArmOnly, .tracksSetAutomation, .tracksSetInstrument, .tracksSetInputMonitoring,
        .pluginsSetParamVerified,
    ]

    /// The mutating operations B2 covers with a verified-write (State A) oracle:
    /// the transport + navigate safe-mutation surface. Each was derived by READING
    /// its dispatcher/channel handler and pinning what its `encodeStateA` envelope
    /// actually emits (cited per oracle below). Like B1 this is an EXPLICIT
    /// increment, not the whole mutating surface — B3 adds the rest.
    ///
    /// COVERAGE CREDIT (#409): defining an oracle here is INVENTORY, not coverage.
    /// R-SEM (`semanticCoverageIncomplete`) is credited to an operation ONLY when it
    /// is live-exercised to a `.passed` semanticReadback verdict (the #284 live
    /// matrix) or covered by a governed release-visible waiver — never by an oracle's
    /// mere existence. So this B2 increment PINS the State-A contract these
    /// transport/navigate writes must satisfy in the future live run; it does NOT
    /// itself reduce the R-SEM static debt.
    ///
    /// DELIBERATELY ABSENT (audited, no State-A envelope to verify — see
    /// `structurallyUnverifiedMutatingOperationIDs`): transport.rewind,
    /// transport.fast_forward, navigate.zoom_to_fit, navigate.toggle_view.
    /// Every one routes ONLY to send-only channels
    /// (MCU / MIDIKeyCommands / CGEvent) whose handlers emit State B
    /// `readback_unavailable` with no read-back — there is no State A to pin, so a
    /// verified-write oracle would have to invent a contract the handler can never
    /// produce. transport.set_cycle_range is excluded a level earlier: it is
    /// registry `.unsupported`, so `mutatingSpecIDs` already filters it out (see
    /// `unsupportedExcludedMutatingOperationIDs`).
    static let phaseB2MutatingOperationIDs: Set<OperationID> = [
        // transport (10 of the 12 audited — rewind/fast_forward are send-only)
        .transportPlay, .transportStop, .transportRecord, .transportPause,
        .transportToggleCycle, .transportToggleMetronome, .transportToggleCountIn,
        .transportToggleAutopunch, .transportSetTempo, .transportGotoPosition,
        // navigate (6 of the 8 audited — zoom_to_fit/toggle_view are send-only)
        .navigateGotoBar, .navigateGotoMarker, .navigateCreateMarker,
        .navigateDeleteMarker, .navigateRenameMarker, .navigateSetZoom,
    ]

    /// The mutating operations B3 covers with a verified-write (State A) oracle:
    /// the project-lifecycle / tracks-topology / system-saga / midi-import
    /// surface — the remaining verified-write mutating ops in the project, tracks,
    /// system, and midi tools that reach a genuine State A. Each was DERIVED BY
    /// READING its dispatcher/channel handler and pinning what the verified path
    /// actually emits (cited per oracle below). Like B1/B2 this is an EXPLICIT
    /// increment, not the whole mutating surface — the edit surface, the
    /// mixer/plugin inserts, and the export/cleanup executors remain future work.
    ///
    /// COVERAGE CREDIT (#409): defining an oracle here is INVENTORY, not coverage.
    /// R-SEM (`semanticCoverageIncomplete`) is credited to an operation ONLY when it
    /// is live-exercised to a `.passed` semanticReadback verdict (the #284 live
    /// matrix) or covered by a governed release-visible waiver — never by an oracle's
    /// mere existence. So this B3 increment PINS the State-A contract these
    /// verified writes must satisfy in the future live run; it does NOT itself
    /// reduce the R-SEM static debt, and it does not change
    /// `ProductionReadinessContracts` coverage-credit logic.
    ///
    /// DELIBERATELY ABSENT (audited, no verifiable State A — see
    /// `structurallyUnverifiedMutatingOperationIDs`): project.new / project.open
    /// (AppleScript lifecycle → honest State B readback_unavailable, never A),
    /// project.launch (a prose success string gated on a running-state poll, not an
    /// HC envelope), tracks.duplicate (VerificationPolicy.none, send-only), and the
    /// send-only midi surface (send_*/mmc_play/mmc_stop/mmc_record/play_sequence/
    /// step_input/create_virtual_port — every one routes to a send-only channel that
    /// emits State B send_only_no_readback with no read-back).
    static let phaseB3MutatingOperationIDs: Set<OperationID> = [
        // project (4 lifecycle ops — standalone bounce joined later, see postClosure (#1695);
        // new/open/launch reach no State A; save_as is envelope-only)
        .projectSave, .projectSaveAs, .projectClose, .projectQuit,
        // tracks (6 — the 4 create_* + delete + record_sequence topology writes)
        .tracksCreateAudio, .tracksCreateInstrument, .tracksCreateDrummer,
        .tracksCreateExternalMIDI, .tracksDelete, .tracksRecordSequence,
        // system (4 — the saga executors + the consent-gated arm-key setup + the
        // support-bundle write)
        .systemSagaExecute, .systemSagaCancel, .systemSetupArmKey,
        .systemExportSupportBundle,
        // midi (2 — the AX-menu import + the bar-path MMC locate; the rest of the
        // midi surface is send-only, see the exclusions)
        .midiImportFile, .midiMMCLocate,
    ]

    /// The mutating operations B4 covers with a verified-execution oracle: the
    /// FINAL uncovered mutating surface — the two plugin-insert paths, the export
    /// executors, the cleanup-apply executor, and the one edit op that reaches a
    /// genuine State A. Each was DERIVED BY READING its dispatcher/channel handler
    /// and pinning what the verified path actually emits (cited per oracle below).
    /// With this increment EVERY supported (non-`.unsupported`) mutating op is
    /// either covered here or carries an audited structural exclusion — the
    /// pure-code mutating oracle inventory is CLOSED (asserted by
    /// `everyMutatingSpecIsCoveredOrAuditedExcluded`).
    ///
    /// COVERAGE CREDIT (#409): defining an oracle here is INVENTORY, not coverage.
    /// R-SEM (`semanticCoverageIncomplete`) is credited to an operation ONLY when it
    /// is live-exercised to a `.passed` semanticReadback verdict (the #284 live
    /// matrix) or covered by a governed release-visible waiver — never by an oracle's
    /// mere existence. So this B4 increment PINS the State-A contract these verified
    /// executions must satisfy in the future live run; it does NOT itself reduce the
    /// R-SEM static debt, and it does not change `ProductionReadinessContracts`.
    ///
    /// DELIBERATELY ABSENT (audited, no State-A envelope — see
    /// `structurallyUnverifiedMutatingOperationIDs`): the 13 send-only edit ops
    /// (undo/redo/cut/copy/paste/delete/select_all/split/join/quantize/
    /// bounce_in_place/normalize/duplicate). Every one routes ONLY to
    /// [.midiKeyCommands, .cgEvent] (RoutingTable) — a blind CC key command or a
    /// CGEvent keystroke — and BOTH channels emit State B (send_only_no_readback /
    /// readback_unavailable) with no edit read-back, so no State A exists.
    /// edit.toggle_step_input is the one edit op that DOES reach State A (its
    /// [.accessibility, …] chain verifies the Step Input Keyboard window open-state
    /// flipped via an AX window-list read-back), so it is covered, not excluded.
    static let phaseB4MutatingOperationIDs: Set<OperationID> = [
        // mixer (1 — the AX slot-popup insert that reads back the slot name)
        .mixerInsertPlugin,
        // plugins (1 — the verified apply-back insert, HC v2 State A)
        .pluginsInsertVerified,
        // project (3 — the two export executors + the cleanup-apply rename executor)
        .projectExportRun, .projectExportResume, .projectCleanupApply,
        // edit (1 — the sole edit op with an AX State-A path; the other 13 are send-only)
        .editToggleStepInput,
    ]

    /// Mutating operations registered AFTER B4 closed the inventory.
    ///
    /// B4 closed the surface as it stood. It could not close it forever: the closure is a property
    /// of the registry, and registering a new mutating operation reopens it. That is not a defect in
    /// B4 — it is what `everyMutatingSpecIsCoveredOrAuditedExcluded` exists to catch, and it did:
    /// registering `edit.move_to_playhead` (#575) failed that invariant until this entry existed.
    ///
    /// So the rule the phases encode is not "B4 was last" but "a mutating operation joins the
    /// covered set or the audited-exclusion set IN THE SAME CHANGE THAT REGISTERS IT". Entries here
    /// are kept separate from B1..B4 because those sets record what was pinned when, and back-dating
    /// a later operation into them would falsify that record.
    ///
    /// `edit.move_to_playhead` belongs on the covered side: the handler re-reads the selected region
    /// and the playhead after the menu click and reaches a genuine State A. `tracks.sort_verified`
    /// joins it in #448: it admits State A only when the independently re-read complete order equals
    /// the caller's requested criterion order.
    static let postClosureMutatingOperationIDs: Set<OperationID> = [
        .editMoveToPlayhead,
        .tracksSetColorVerified,
        .tracksSortVerified,
        // Explicit Mixer final-state mode only; omitted blind toggles remain State B.
        .navigateToggleView,
        .navigateCaptureMarkers,
        .projectApplySessionRepair,
        .midiExportTrackMIDI, .midiReadTrackNotes,
        .midiTransformRegion,
        .mixerBank,
        .mixerSetOutputVerified,
        // #1695: standalone bounce reaches State A only when the written file's header matches.
        .projectBounce,
        .projectTempoMode,
        .projectSetTempoEvent,
        // #1906: State A only after two Logic open/save round trips read every edited value back.
        .projectOfflineEdit,
    ]

    /// Every mutating operation the table covers: the B1 verified-write increment
    /// UNION the B2 transport/navigate increment UNION the B3
    /// project/tracks/system/midi increment UNION the B4 plugin-insert / export /
    /// cleanup / edit increment, UNION anything registered after B4 closed the
    /// inventory. Together with `structurallyUnverifiedMutatingOperationIDs` these
    /// account for the ENTIRE mutating surface
    /// (`everyMutatingSpecIsCoveredOrAuditedExcluded`), so no mutating spec is left
    /// implicitly uncovered — an invariant that is maintained on every change, not
    /// established once.
    static var coveredMutatingOperationIDs: Set<OperationID> {
        phaseB1MutatingOperationIDs
            .union(phaseB2MutatingOperationIDs)
            .union(phaseB3MutatingOperationIDs)
            .union(phaseB4MutatingOperationIDs)
            .union(postClosureMutatingOperationIDs)
    }

    /// The mutating surface (non-`.unsupported`), from the registry. Coverage is
    /// INCREMENTAL — unlike `coveredSpecIDs`, the table need not cover all of this
    /// yet; `phaseB1MutatingOperationIDs` is the covered subset.
    static var mutatingSpecIDs: Set<OperationID> {
        Set(
            OperationRegistry.specs
                .filter { $0.mutability == .mutating && $0.availability != .unsupported }
                .map(\.id)
        )
    }

    /// Every operation the table may legitimately carry an oracle for: the FULLY
    /// covered read-only surface UNION the mutating surface. An oracle outside
    /// this union is dead weight (no spec) or bound to an unsupported spec — the
    /// census forbids both.
    static var supportedOracleSurface: Set<OperationID> {
        coveredSpecIDs.union(mutatingSpecIDs)
    }

    /// Mutating ops deliberately excluded from the verified-write oracle set,
    /// each with the reason. Most are structurally unable to reach State A. A
    /// post-closure operation can also remain here while its live State-A
    /// contract is expressly pending; it must not receive a fixture that would
    /// imply an unrun live proof. Kept EXPLICIT so the exclusion is a reviewed
    /// decision, not an accidental gap: the census asserts each is a real
    /// mutating spec, is DISJOINT from the covered set, and carries a reason —
    /// so the uncovered complement is never fully implicit.
    static let structurallyUnverifiedMutatingOperationIDs: [OperationID: String] = [
        .tracksStack:
            // #1687. Every write re-reads stack membership itself, by toggling each stack's Mixer
            // disclosure; no logic:// resource publishes membership, so an independent oracle has
            // nothing to compare it with.
            "stack membership is readable only through the operation's own disclosure-toggle read; "
            + "no independent logic:// resource publishes it, so it cannot earn semantic qualification credit",
        .systemDialogRespond:
            "#1696: answers whichever dialog is open, so a fixture-free drive has no dialog to answer; "
            + "its readback is the dialog read again after the press, not an independent logic:// resource",
        .systemSetupMIDIKeyCommands:
            "the public surface is check-only and drives Logic's Key Commands UI, but its exact-row "
            + "inspection is the operation's own evidence; no independent logic:// resource publishes "
            + "the assignment source or current binding, so it cannot earn semantic qualification credit",
        .systemSetupControlSurface:
            // Arrived on main after this inventory closed (#891). NOT back-dated into one of the
            // phase sets: those record what was pinned when, and putting a later operation into
            // one would falsify that record -- the same reasoning that kept `region.move` out of
            // `phaseB4MutatingOperationIDs`.
            //
            // The exclusion is about the TARGET, not our routing. What this operation changes
            // lives in `~/Library/Preferences/com.apple.logic.pro.cs` and in Logic's Control
            // Surface Setup window; no `logic://` resource publishes either, so there is nothing
            // for an independent readback to read. Its own evidence is MCU feedback arriving
            // after the write, which is the operation vouching for itself. A State-A fixture here
            // would pin a contract no reader can check.
            "no independent readback exists — the installed surface and its two MIDI port "
            + "bindings live in Logic's preferences and its Setup window, and no logic:// resource "
            + "publishes either, so the only confirmation available is the operation's own MCU "
            + "feedback",
        .mixerSetInputBusVerified:
            "semantic oracle pending — a bounded native round trip verifies the checked bus "
            + "input, physical output and unchanged strip count, but no independent typed-source "
            + "readback oracle exists; the writer's same-host menu receipt is not independent qualification evidence",
        .mixerSetSendOutputVerified:
            "semantic oracle pending — bounded native round trips verify one occupied send's "
            + "checked destination and unchanged strip count, but no independent typed-source "
            + "readback oracle exists; the writer's same-host menu receipt is not independent qualification evidence",
        .mixerSetSendBypassVerified:
            "semantic oracle pending — a bounded native occupied-send bypass round trip exists, "
            + "but no audited qualification write-and-restore recipe or independent readback "
            + "oracle exists; the handler's checkbox receipt is not independent qualification evidence",
        .mixerSetSendLevelVerified:
            "semantic oracle pending — only three occupied-send numeric-editor values have bounded "
            + "native provider evidence; no audited public write-and-restore recipe or independent "
            + "readback oracle exists, and the handler's display receipt is not independent qualification evidence",
        .mixerSetSendModeVerified:
            "semantic oracle pending — occupied-send mode requires its own audited write-and-restore "
            + "recipe and independent readback oracle; a same-host checked-menu receipt is not independent qualification evidence",
        .mixerEnsureAuxBusVerified:
            "semantic oracle pending — a bounded native run exists (#967), but no audited qualification "
            + "write-and-restore recipe reads the made Aux independently",
        .mixerRemoveAuxBusVerified:
            "semantic oracle pending — it takes the receipt of ensure_aux_bus_verified in the same server (#967); "
            + "no audited qualification recipe exists",
        .mixerGetSideChainVerified:
            "semantic oracle pending — it opens and closes the plug-in's window to read the pop-up (#291 R4); no "
            + "logic:// resource publishes a side chain source independently",
        .mixerSetSideChainVerified:
            "semantic oracle pending — a bounded native run exists (#291 R4), but no logic:// resource publishes "
            + "a side chain source independently",
        .mixerRemovePlugin:
            "semantic oracle pending — a bounded native insert-then-remove round trip exists "
            + "(#1618), but no audited qualification write-and-restore recipe or independent "
            + "readback oracle exists",
        .editReadChords:
            "semantic oracle pending — the Chord Track read shows the hidden Chord Track for the read "
            + "and hides it again (#1588); no logic:// resource publishes chords independently",
        .editWriteChord:
            "semantic oracle pending — a bounded native write-and-readback on fixture copies exists "
            + "(#1588), but no audited qualification write-and-restore recipe or independent "
            + "readback oracle exists",
        .editCreateRegion:
            "semantic oracle pending — the new region is read back from the Tracks area (#1588), but no audited "
            + "qualification create-and-remove recipe or independent readback oracle exists",
        .editRenameRegion:
            "semantic oracle pending — a bounded native rename-and-restore round trip exists "
            + "(#1588), but no audited qualification write-and-restore recipe or independent "
            + "readback oracle exists",
        .pluginsApplyParametersVerified:
            "semantic oracle pending — the list is proved by Logic's own text on the OSC surface, which is "
            + "also what wrote it; no independent readback shows every parameter (#955)",
        .pluginsUndoParametersVerified:
            "semantic oracle pending — undoes a list of the same session; read back on the surface "
            + "that wrote it, with no independent readback of every parameter (#955)",
        .pluginsSetBypassVerified:
            "semantic oracle pending — a bounded native insert-slot bypass round trip exists, "
            + "but no audited qualification write-and-restore recipe or independent readback "
            + "oracle exists; the handler's checkbox receipt is not independent qualification evidence",
        .pluginsSetEQBandVerified:
            "live 2026-08-30 evidence establishes the Channel EQ raw AXValue ranges and "
            + "one-step increment-walk behavior only; no end-to-end write/readback round "
            + "trip has been run, so a State-A fixture would claim qualification not yet earned",
        // B2 audit: these four transport/navigate ops route ONLY to send-only
        // channels and their handlers can never reach State A. Kept explicit so
        // their absence from the B2 increment is a reviewed decision, not a gap.
        .transportRewind:
            "AX route [.accessibility] (one write on the bar slider of the position display, #1516); it can answer "
            + "State A from that display, but no independent semantic oracle checks that readback yet",
        .transportFastForward:
            "AX route [.accessibility], like rewind; no independent semantic oracle checks its readback yet",
        .transportRewindContinuous:
            "send-only — the MCU Rewind button (#1692); Logic keeps winding until a stop, so "
            + "the press has no end position to read back and no State A to verify",
        .transportFastForwardContinuous:
            "send-only — the MCU Forward button (#1692); winding continues until a stop, "
            + "so like rewind_continuous no State A exists",
        .navigateZoomToFit:
            "AX route [.accessibility] (the Tracks area's zoom sliders); it can answer State A from the regions' "
            + "frames, but no independent semantic oracle checks that readback yet",
        // B3 audit: project-lifecycle / tracks-topology / midi-send ops that
        // structurally cannot reach State A. Kept explicit so their absence from
        // the B3 increment is a reviewed decision, not a gap.
        .projectNew:
            "AppleScript lifecycle write — chain [.appleScript, .cgEvent]; the successful "
            + "new-document path wraps through AppleScriptChannel.wrapMutatingResult, which "
            + "always emits honest State B readback_unavailable. The front-document-identity "
            + "change only gates State C-vs-B (didFrontDocumentChange), never State A, so no "
            + "verified-write envelope is emitted",
        .projectOpen:
            "AppleScript lifecycle write — chain [.appleScript]; openProjectViaWorkspace returns "
            + "a plain 'Opened: <path>' success that wrapMutatingResult wraps as State B "
            + "readback_unavailable. No State A envelope exists",
        .projectLaunch:
            "ProjectDispatcher.runLifecycleScript returns a prose success string "
            + "('Logic Pro launched') gated on a running-state poll, NOT an HonestContract "
            + "State-A envelope — there is no state/verified/success envelope to compose a "
            + "verified-write oracle from",
        .tracksDuplicate:
            "AX route [.accessibility] (one press of Logic's Track menu item); it can answer State A from its "
            + "own readback of the track names, but no independent semantic oracle checks that readback yet",
        .midiSendNote:
            "send-only VerificationPolicy.none — routes [.coreMIDI], whose handler emits State B "
            + "send_only_no_readback; a raw MIDI note send has no read-back and no State A",
        .midiSendChord:
            "send-only VerificationPolicy.none — routes [.coreMIDI] → State B "
            + "send_only_no_readback; a chord send is echo-less, so no State A exists",
        .midiSendCC:
            "send-only VerificationPolicy.none — routes [.coreMIDI] → State B "
            + "send_only_no_readback; a control-change send has no read-back and no State A",
        .midiSendProgramChange:
            "send-only VerificationPolicy.none — routes [.coreMIDI] → State B "
            + "send_only_no_readback; a program-change send is echo-less, so no State A",
        .midiSendPitchBend:
            "send-only VerificationPolicy.none — routes [.coreMIDI] → State B "
            + "send_only_no_readback; a pitch-bend send has no read-back and no State A",
        .midiSendAftertouch:
            "send-only VerificationPolicy.none — routes [.coreMIDI] → State B "
            + "send_only_no_readback; an aftertouch send is echo-less, so no State A",
        .midiSendSysEx:
            "send-only VerificationPolicy.none — routes [.coreMIDI] → State B "
            + "send_only_no_readback; a SysEx send has no read-back and no State A",
        .midiPlaySequence:
            "send-only VerificationPolicy.none — routes [.coreMIDI], which streams the note "
            + "sequence and returns State B send_only_no_readback; there is no arrangement "
            + "read-back and no State A",
        .midiStepInput:
            "send-only VerificationPolicy.none — routes [.coreMIDI] step-input send → State B "
            + "send_only_no_readback; the stepped note has no read-back and no State A",
        .midiCreateVirtualPort:
            "VerificationPolicy.none — CoreMIDIChannel.createSendOnlyPort creates a send-only "
            + "virtual port and returns State B send_only_no_readback; port creation exposes no "
            + "verified read-back and no State A",
        .midiMMCPlay:
            "send-only VerificationPolicy.none — routes mmc.play to [.coreMIDI]; the MMC "
            + "transport SysEx is echo-less (State B send_only_no_readback), so no State A exists",
        .midiMMCStop:
            "send-only VerificationPolicy.none — routes mmc.stop to [.coreMIDI]; the MMC "
            + "transport SysEx is echo-less (State B send_only_no_readback), so no State A exists",
        .midiMMCRecord:
            "send-only VerificationPolicy.none — routes mmc.record_strobe to [.coreMIDI]; the MMC "
            + "record SysEx is echo-less (State B send_only_no_readback), so no State A exists",
        // The Edit menu commands can answer State A from their own readback of the regions (Undo and
        // Redo: of the tracks, the Mixer and the regions).
        .editUndo:
            "AX route [.accessibility] (one press of Logic's Edit menu item); it can answer State A from its "
            + "own readback, but no independent semantic oracle checks that readback yet",
        .editRedo:
            "AX route [.accessibility] (one press of Logic's Edit menu item); it can answer State A from its "
            + "own readback, but no independent semantic oracle checks that readback yet",
        .editCut:
            "AX route [.accessibility] (one press of Logic's Edit menu item); it can answer State A from its "
            + "own readback, but no independent semantic oracle checks that readback yet",
        .editCopy:
            "AX route [.accessibility] (one press of Logic's Edit menu item); it can answer State A from its "
            + "own readback, but no independent semantic oracle checks that readback yet",
        .editPaste:
            "AX route [.accessibility] (one press of Logic's Edit menu item); it can answer State A from its "
            + "own readback, but no independent semantic oracle checks that readback yet",
        .editDelete:
            "AX route [.accessibility] (one press of Logic's Edit menu item); it can answer State A from its "
            + "own readback, but no independent semantic oracle checks that readback yet",
        .editSelectAll:
            "AX route [.accessibility] (one press of Logic's Edit menu item); it can answer State A from its "
            + "own readback, but no independent semantic oracle checks that readback yet",
        .editSplit:
            "AX route [.accessibility] (one press of Logic's Edit menu item); it can answer State A from its "
            + "own readback, but no independent semantic oracle checks that readback yet",
        .editJoin:
            "AX route [.accessibility] (one press of Logic's Edit menu item); it can answer State A from its "
            + "own readback, but no independent semantic oracle checks that readback yet",
        .editRegionTempo:
            "semantic oracle pending — the independent Region inspector read and inverse need a live audio fixture (#304)",
        .editQuantize:
            "send-only — routes [.midiKeyCommands, .cgEvent] (blind CC key command / Q "
            + "keystroke); the dispatcher maps its unverified State B to isError, and neither "
            + "channel reads the quantized grid back, so no State A exists",
        .editBounceInPlace:
            "AX route [.accessibility] (File > Bounce > Regions in Place); it can answer State A from its own "
            + "region readback, but no independent semantic oracle checks that readback yet",
        .editNormalize:
            "AX route [.accessibility] (Functions > Normalize Region Gain); it can answer State A from the name of "
            + "the Undo step, but no independent semantic oracle checks that readback yet",
        .editDuplicate:
            "AX route [.accessibility] (#1692: Edit > Repeat > Once, selection or all_regions); "
            + "it can answer State A from its own region readback, but no independent semantic "
            + "oracle checks that readback yet, so independent qualification is pending",
    ]

    /// Mutating ops that never enter the oracle surface at all because the
    /// registry marks them `.unsupported` — `mutatingSpecIDs` filters
    /// `availability != .unsupported`, so they are excluded a level BEFORE the
    /// structural-exclusion list above (which is for SUPPORTED mutating specs that
    /// still lack a State-A envelope). Kept explicit + reasoned so the
    /// `.unsupported` exclusion is documented, not merely implied by the filter.
    static let unsupportedExcludedMutatingOperationIDs: [OperationID: String] = [
        .transportSetCycleRange:
            "registry .unsupported — Logic 12.x exposes no numeric cycle-locator AX fields, "
            + "so AccessibilityChannel.defaultSetCycleRange fails closed with State C "
            + "not_implemented and can never verify a write; excluded from mutatingSpecIDs",
    ]

    static let all: [OperationOracle] = [
        systemDialogState,
        systemDoctor,
        systemPermissions,
        systemRefreshCache,
        systemHelp,
        systemListRecentTraces,
        systemGetTrace,
        systemClearTraces,
        systemSagaPreflight,
        systemSagaStatus,
        pluginsGetInventory,
        pluginsGetHostParameterManifest,
        pluginsGetParamVerified,
        pluginsPlanParameterChanges,
        pluginsGetParametersVerified,
        pluginsGetChannelEQStateVerified,
        projectIsRunning,
        projectGetRegions,
        projectExportPlan,
        projectAudit,
        projectInspectSession,
        projectPlanSessionRepair,
        projectOrganizePlan,
        projectOfflineRead,
        projectCleanupPlan,
        audioAnalyzeFile,
        audioAnalyzeSpectrum,
        audioRecommendEQ,
        audioRecommendCompressor,
        audioCompareSpectra,
        mixerGetOutputVerified,
        mixerGetSendDestinationVerified,
        mixerGetSendBypassVerified,
        mixerGetInputBusVerified,
        midiListPorts,
        midiReadSelectedRegionEvents,
        midiReadRegionEvents,
        tracksListLibrary,
        tracksScanLibrary,
        tracksResolvePath,
        tracksScanPluginPresets,
        // #373 Phase B1 — verified-write safe-mutation oracles (State A).
        mixerSetVolume,
        mixerSetPan,
        mixerSetMasterVolume,
        tracksSelect,
        tracksRename,
        tracksSetColorVerified,
        tracksSortVerified,
        tracksMute,
        tracksSolo,
        tracksArm,
        tracksArmOnly,
        tracksSetAutomation,
        tracksSetInstrument,
        tracksSetInputMonitoring,
        pluginsSetParamVerified,
        // #373 Phase B2 — transport + navigate safe-mutation oracles (State A).
        transportPlay,
        transportStop,
        transportRecord,
        transportPause,
        transportToggleCycle,
        transportToggleMetronome,
        transportToggleCountIn,
        transportToggleAutopunch,
        transportSetTempo,
        transportGotoPosition,
        navigateGotoBar,
        navigateGotoMarker,
        navigateCaptureMarkers,
        navigateCreateMarker,
        navigateDeleteMarker,
        navigateRenameMarker,
        navigateSetZoom,
        // #373 Phase B3 — project/tracks/system/midi verified-write oracles.
        projectSave,
        projectClose,
        projectQuit,
        projectSaveAs,
        tracksCreateAudio,
        tracksCreateInstrument,
        tracksCreateDrummer,
        tracksCreateExternalMIDI,
        tracksDelete,
        tracksRecordSequence,
        systemSagaExecute,
        systemSagaCancel,
        systemSetupArmKey,
        systemExportSupportBundle,
        midiImportFile,
        midiMMCLocate,
        // #373 Phase B4 — plugin-insert / export / cleanup / edit verified-execution oracles.
        mixerInsertPlugin,
        pluginsInsertVerified,
        projectBounce,
        projectExportRun,
        projectExportResume,
        projectCleanupApply,
        editToggleStepInput,
        // #575 — registered after B4 closed the inventory; see
        // `postClosureMutatingOperationIDs` for why it is kept out of the phase sets.
        editMoveToPlayhead,
        navigateSetMixerVisibility,
        projectApplySessionRepair,
        midiExportTrackMIDI, midiReadTrackNotes,
        midiTransformRegion,
        mixerBank,
        mixerSetOutputVerified,
        projectTempoMode,
        projectSetTempoEvent,
        projectOfflineEdit,
    ]

    static let byOperationID: [OperationID: OperationOracle] = Dictionary(
        uniqueKeysWithValues: all.map { ($0.operationID, $0) }
    )

    /// Escape-hatch tax.
    ///
    /// DEVIATION from the ratified design, reported rather than improvised: the
    /// ratified budget was "≤5 of the set may be .custom". Against the real
    /// handler shapes that budget is infeasible — SEVEN read-only operations
    /// cannot carry any declarative VALUE constraint:
    ///
    ///   * prose bodies, no key to bind to:
    ///       system.permissions, system.refresh_cache, system.help
    ///   * bare-scalar body, no key to bind to:
    ///       project.is_running
    ///   * JSON with zero constant-valued fields:
    ///       midi.list_ports, tracks.list_library, tracks.resolve_path
    ///
    /// The root cause is a gap in the constraint data model, not laziness: a
    /// constraint binds to ONE payload and has no cross-check case, and there is
    /// no implication case. For these nine the only honest checks ARE
    /// cross-checks and conditionals. Forcing them under a numeric cap would
    /// have produced tautological oracles (`enumMember` over a field a
    /// `typedField` already types) — checkbox oracles of exactly the kind this
    /// ticket exists to forbid.
    ///
    /// So the cap is replaced by something stricter than "≤5": an explicit
    /// allowlist. A new `.custom` oracle cannot appear without editing this set,
    /// which is the scrutiny the budget was reaching for.
    ///
    /// Phase B recommendation: add `.crossCheck` and `.implies` constraint cases;
    /// midi.list_ports, tracks.list_library, tracks.resolve_path and
    /// project.is_running all become declarative, taking the hatch back to the
    /// three irreducible prose bodies.
    static let sanctionedCustomOperationIDs: Set<OperationID> = [
        .systemDoctor,
        .systemPermissions,
        .systemRefreshCache,
        .systemHelp,
        .projectIsRunning,
        .midiListPorts,
        // The partial Event List body has nested region/cell invariants and deliberately
        // withholds ownership, timing and traversal credit. Flat constraints cannot express
        // the cell union or the relationship between start_bar and end_bar.
        .midiReadSelectedRegionEvents,
        .midiReadRegionEvents,
        .tracksListLibrary,
        .tracksResolvePath,
        // Entered deliberately, not to get past the guard that stopped this change. A flat
        // constraint list cannot express what this oracle has to check: `complete` decides which
        // scope is legal and whether `reason` is required, and the model has no implication case.
        // Expressing it as an enum over both scopes would accept a response claiming
        // `complete: true` while naming the viewport scope -- weaker than what it replaces.
        .projectGetRegions,
        // Same shape as projectGetRegions: two success branches, and a flat list can only pin one.
        .audioRecommendEQ,
        // Conditional parameter/refusal rows need a row-to-parameter bijection and exact counts.
        .pluginsGetHostParameterManifest,
        // The catalog's checkbox/slider distinction and conditional display status require
        // the custom response validator below, not a single numeric field constraint.
        .pluginsGetParamVerified,
        // Eight ordered bands have conditional numeric/choice/Boolean fields and
        // separate plugin enable/bypass semantics; flat constraints cannot express these.
        .pluginsGetChannelEQStateVerified,
        // Conditional Boolean/numeric before-values and deltas need per-entry checks.
        .pluginsPlanParameterChanges,
        // Every row and its place, and a count that has to match them.
        .pluginsGetParametersVerified,
        // Advice or a named refusal, as audioRecommendEQ.
        .audioRecommendCompressor,
    ]

    static var customOracles: [OperationOracle] { all.filter { $0.strength == .custom } }

    // MARK: - system

    static let systemDoctor = OperationOracle(
        custom: .systemDoctor,
        reason: "The first screen is prose. Verify the measured client, a verdict and one action within the line budget."
    ) { data, _ in
        guard let text = String(data: data, encoding: .utf8) else { return false }
        let lines = text.components(separatedBy: "\n")
        guard (3...12).contains(lines.count), let first = lines.first,
              !lines.contains(where: { $0.isEmpty || $0.contains("/Users/") }) else { return false }
        let name = String(first.dropLast(" · Server check".count))
        let named = first.hasSuffix(" · Server check") && name != "unknown" && DoctorClient(name: name).name == name
        return (first == "Server check" || named)
            && lines[1].hasSuffix(".") && lines[2].hasSuffix(".")
    }

    // SystemDispatcher `case "permissions"` → toolTextResult(status.summary).
    // PermissionChecker.summary is human-readable prose, one line per
    // permission, each ending in a state label.
    static let systemPermissions = OperationOracle(
        custom: .systemPermissions,
        reason: """
            The handler returns PermissionChecker.summary — human-readable prose, \
            not JSON. There is no key-addressable field for a declarative \
            constraint to bind to, so the four required permission lines and \
            their legal state labels are asserted in the closure.
            """
    ) { responseData, _ in
        guard let text = String(data: responseData, encoding: .utf8) else { return false }
        let requiredPrefixes = [
            "Accessibility: ",
            "Automation (Logic Pro): ",
            "Automation (System Events): ",
            "PostEvent (CGEvent): ",
        ]
        // The closed set of line remainders PermissionChecker.summary can emit:
        // State.summaryLabel's three values, plus the one hardcoded variant the
        // Automation (Logic Pro) notVerifiable branch appends. Matched EXACTLY —
        // a prefix match would accept "granted_evil" or "NOT GRANTEDish" and
        // wave through a label this code has never seen.
        let legalLabels: Set<String> = [
            "granted",
            "NOT GRANTED",
            "NOT VERIFIABLE",
            "NOT VERIFIABLE (Logic Pro not running)",
            "NOT VERIFIABLE (Logic Pro is running, macOS gave no answer)",
        ]
        let lines = text.split(separator: "\n").map(String.init)
        return requiredPrefixes.allSatisfy { prefix in
            guard let line = lines.first(where: { $0.hasPrefix(prefix) }) else { return false }
            return legalLabels.contains(String(line.dropFirst(prefix.count)))
        }
    }

    // SystemDispatcher `case "refresh_cache"` → one of exactly two sentences,
    // depending on whether an AX fallback poller is attached.
    static let systemRefreshCache = OperationOracle(
        custom: .systemRefreshCache,
        reason: """
            The handler returns a bare prose sentence, not JSON. The legal \
            bodies are a closed two-element set, but with no JSON key to bind \
            an enumMember constraint to, the set is enumerated in the closure.
            """
    ) { responseData, _ in
        guard let text = String(data: responseData, encoding: .utf8) else { return false }
        let legalBodies = [
            "State refresh completed via AX fallback poller.",
            "State refresh triggered. Cache will be updated on next poll cycle.",
        ]
        return legalBodies.contains(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // SystemDispatcher `case "help"` → Self.helpText(for: category). The
    // qualification probe passes category "system" (QualificationTransport
    // .probeParams), so the body must be the logic_system section — not the
    // full help, and not another dispatcher's section.
    static let systemHelp = OperationOracle(
        custom: .systemHelp,
        reason: """
            The handler returns a formatted help document, not JSON. The check \
            that matters — that the probe's `category:"system"` was honoured and \
            the section documents the real logic_system surface — is a prose \
            assertion no key-addressable constraint can express.
            """
    ) { responseData, _ in
        guard let text = String(data: responseData, encoding: .utf8) else { return false }
        // Honouring `category:"system"` means the SYSTEM section, not full help.
        guard text.hasPrefix("logic_system commands:") else { return false }
        // The section must document the system commands the registry exposes.
        let requiredCommands = [
            "health", "permissions", "refresh_cache", "list_recent_traces",
            "get_trace", "clear_traces", "saga_preflight", "saga_execute",
            "saga_status", "saga_cancel", "help",
        ]
        guard requiredCommands.allSatisfy({ text.contains("\n  \($0)") || text.contains("  \($0) ") })
        else {
            return false
        }
        // The category enumeration must list every accepted help category.
        return text.contains("Categories: transport, tracks, mixer, midi, edit, "
            + "navigate, project, audio, plugins, system")
    }

    // SystemDispatcher `case "dialog_state"` (#1696) → {"operation","open",...}; `open` is the
    // one field present whether or not a dialog is showing.
    static let systemDialogState = OperationOracle(
        .systemDialogState,
        strength: .shapeAndDomain,
        constraints: [
            .typedField(key: "open", type: .bool),
            .enumMember(key: "operation", allowed: ["system.dialog_state"]),
        ],
        independentReadbackDeferral: QualificationDeferral(
            code: .semanticValidatorUnavailable,
            detail: "The dialog is read once from AX; no logic:// resource publishes the open dialog independently"
        )
    )

    // SystemDispatcher `case "list_recent_traces"` →
    // {"traces":[{trace_id, operation_id, phase_count, readback_state?}]}.
    // The qualification drive seeds exactly one saga_execute trace before this
    // probe runs, so the list cannot be empty and its entries cannot be hollow:
    // a trace claiming zero phases is a lie about what was recorded.
    static let systemListRecentTraces = OperationOracle(
        .systemListRecentTraces,
        strength: .shapeAndDomain,
        constraints: [
            .typedField(key: "traces", type: .array),
            .nonEmptyArray(key: "traces"),
            .typedField(key: "traces.0.trace_id", type: .string),
            .typedField(key: "traces.0.operation_id", type: .string),
            .numericRange(key: "traces.0.phase_count", min: 1, max: 100_000),
        ]
    )

    // SystemDispatcher `case "get_trace"` →
    // {"trace_id", "operation_id", "events":[{phase, timestamp, attributes}]}.
    // The probe always reads back the trace the drive seeded, and the drive
    // seeds it via system.saga_execute (QualificationTransport asserts
    // `$0.operationID == OperationID.systemSagaExecute.rawValue`), so the
    // operation_id is exactly pinnable — this oracle catches a handler that
    // returns SOME trace rather than the requested one.
    static let systemGetTrace = OperationOracle(
        .systemGetTrace,
        strength: .shapeAndDomain,
        constraints: [
            .typedField(key: "trace_id", type: .string),
            .valueEquals(key: "operation_id", expected: .string(OperationID.systemSagaExecute.rawValue)),
            .nonEmptyArray(key: "events"),
            .enumMember(key: "events.0.phase", allowed: TracePhase.allCases.map(\.rawValue)),
        ]
    )

    // SystemDispatcher `case "clear_traces"` success →
    // {"success":true, "receipt_path":String, "cleared_trace_count":Int}.
    // NOTE: unreachable under the current probe, which sends `confirmed:false`
    // on purpose so qualification never destroys diagnostic evidence. That
    // yields a typed State C and the runner classifies on isError before the
    // oracle is consulted. The oracle still pins the success contract so a
    // future confirmed probe (or a handler regression) is checked.
    static let systemClearTraces = OperationOracle(
        .systemClearTraces,
        strength: .shapeAndDomain,
        constraints: [
            .valueEquals(key: "success", expected: .bool(true)),
            .typedField(key: "receipt_path", type: .string),
            .numericRange(key: "cleared_trace_count", min: 0, max: 100_000),
        ]
    )

    // SystemDispatcher `case "saga_preflight"` → SagaWire.sessionFields +
    // {"ok", "issues", "before_state_availability", "writes_performed": 0}.
    // writes_performed == 0 is the load-bearing honesty claim: a preflight that
    // wrote anything is a contract violation regardless of what it reports.
    static let systemSagaPreflight = OperationOracle(
        .systemSagaPreflight,
        strength: .shapeAndDomain,
        constraints: [
            .valueEquals(key: "writes_performed", expected: .number(0)),
            .valueEquals(key: "journal_scope", expected: .string("session")),
            .valueEquals(
                key: "journal_persistence",
                expected: .string("cleared_on_server_session_end")
            ),
            .valueEquals(key: "journal_survives_process_restart", expected: .bool(false)),
            .typedField(key: "ok", type: .bool),
            .typedField(key: "issues", type: .array),
        ]
    )

    // SystemDispatcher `case "saga_status"` success → sessionFields +
    // {"idempotency_key", "record": {"status", ...}}.
    // NOTE: unreachable under the current probe, which asks for the key
    // "qualification-read-probe" that no probe ever creates a record for; the
    // handler answers elementNotFound (State C, isError) and the runner
    // classifies before the oracle runs. The oracle pins the success contract.
    static let systemSagaStatus = OperationOracle(
        .systemSagaStatus,
        strength: .shapeAndDomain,
        constraints: [
            .valueEquals(key: "journal_scope", expected: .string("session")),
            .valueEquals(key: "journal_survives_process_restart", expected: .bool(false)),
            .typedField(key: "idempotency_key", type: .string),
            .enumMember(
                key: "record.status",
                allowed: ["in_progress", "cancellation_requested", "cancelled", "completed"]
            ),
        ]
    )

    // MARK: - plugins

    // AccessibilityChannel+VerifiedPlugins `defaultGetPluginInventory` success →
    // HC v2 envelope + {track, plugins_source, plugins, complete, ...}.
    // NOTE: unreachable under the current probe, which sends empty params; the
    // handler requires a track or strip address and answers a typed HC v2 invalid_params State C.
    static let pluginsGetInventory = OperationOracle(
        .pluginsGetInventory,
        strength: .shapeAndDomain,
        constraints: [
            .valueEquals(key: "hc_schema", expected: .number(2)),
            // State A ONLY. State B is an honest `readback_unavailable` — the
            // handler is telling us it could not see the insert chain, and its
            // extras omit `plugins` entirely. Two reasons this must not qualify:
            //   1. Semantics: a qualification `passed` means the operation was
            //      SEMANTICALLY VERIFIED. State B is by construction unverified;
            //      passing it would launder "I couldn't check" into "checked".
            //   2. Consistency: allowing {A,B} while requiring a typed `plugins`
            //      array would false-FAIL every honest State B, since B omits it.
            // Resolved strict rather than loose: pin A, keep the plugins array.
            .valueEquals(key: "state", expected: .string("A")),
            .anyOf([
                [.numericRange(key: "track", min: 0, max: 10_000)],
                [.integerMinimum(key: "mixer_strip_index", min: 0), .typedField(key: "mixer_strip_name", type: .string),
                 .typedField(key: "target_ref", type: .string), .typedField(key: "target_fingerprint", type: .string),
                 .valueEquals(key: "plugins_source", expected: .string("ax"))],
            ]),
            .typedField(key: "plugins", type: .array),
        ]
    )

    // AccessibilityChannel `defaultGetHostParameterManifest` returns one target-bound,
    // unapproved Controls-view census. The rows and parameters are conditional and must be
    // checked as a bijection: a flat constraint list cannot prove that readable/unreadable
    // parameter rows retain their physical row indices while every refusal remains counted.
    // This validates the response contract only. The same AX acquisition emits both the
    // manifest and its evidence, and Logic exposes no trusted plug-in build identifier, so it
    // deliberately retains an independent-readback deferral.
    static let pluginsGetHostParameterManifest = OperationOracle(
        custom: .pluginsGetHostParameterManifest,
        reason: "The Controls-view manifest has conditional parameter/refusal rows whose physical indices, roles, classifications and exact counts must agree; the flat constraint model cannot express that row-to-parameter bijection.",
        independentReadbackDeferral: QualificationDeferral(
            code: .semanticValidatorUnavailable,
            detail: "The manifest rows, identity evidence and caller-expected build fingerprint come from one AX acquisition; no independent build or typed parameter readback exists"
        )
    ) { responseData, _ in
        func nonEmptyString(_ value: Any?) -> String? {
            guard let value = value as? String else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        func exactNonnegativeInt(_ value: Any?) -> Int? {
            guard let value,
                  let number = JSONInspector.number(of: value),
                  number.isFinite, number >= 0,
                  let exact = Int(exactly: number) else { return nil }
            return exact
        }
        func exactBool(_ value: Any?, _ expected: Bool) -> Bool {
            guard let value, JSONInspector.isBoolean(value), let boolean = value as? Bool else {
                return false
            }
            return boolean == expected
        }
        func nullableString(_ value: Any?) -> Bool {
            value is NSNull || value is String
        }
        func nullableNonEmptyString(_ value: Any?) -> Bool {
            value is NSNull || nonEmptyString(value) != nil
        }
        func nullableBoolean(_ value: Any?) -> Bool {
            guard let value else { return false }
            return value is NSNull || JSONInspector.isBoolean(value)
        }
        func nullableObservedScalar(_ value: Any?) -> Bool {
            guard let value else { return false }
            if value is NSNull || value is String || JSONInspector.isBoolean(value) {
                return true
            }
            return JSONInspector.number(of: value)?.isFinite == true
        }
        func parameterName(from label: String) -> String {
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            let withoutColon = trimmed.hasSuffix(":") ? String(trimmed.dropLast()) : trimmed
            return withoutColon.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // A shortened slot remains literal in the insert fingerprint. Only the
        // passive reader can bind that measured spelling to a full editor name.
        func matchesPlugin(_ slot: String, _ name: String, receipt: [String: Any]) -> Bool {
            if let stockID = VerifiedPluginCatalog.pluginID(forObservedName: name) {
                return slot == stockID
            }
            let expected = AccessibilityChannel.passiveManifestDisplayName(for: slot)
            guard expected.utf8.elementsEqual(name.utf8) else { return false }
            if slot.utf8.elementsEqual(expected.utf8) { return true }
            return (receipt["parameters"] as? [[String: Any]])?.isEmpty == false
                && exactBool(receipt["opener_action_attempted"], false)
                && exactBool(receipt["plugin_view_restore_attempted"], false)
        }
        func targetFingerprintMatchesIdentity(
            _ fingerprint: String,
            trackIndex: Int,
            insert: Int,
            pluginID: String,
            identity: [String: Any]
        ) -> Bool {
            let bytes = Array(fingerprint.utf8)
            let trackPrefix = Array("\(trackIndex):".utf8)
            guard bytes.starts(with: trackPrefix) else { return false }
            let lengthStart = trackPrefix.count
            guard lengthStart < bytes.count,
                  let lengthEnd = bytes[lengthStart...].firstIndex(of: 58),
                  lengthStart < lengthEnd,
                  let nameLength = Int(String(
                    decoding: bytes[lengthStart..<lengthEnd],
                    as: UTF8.self
                  )),
                  nameLength >= 0 else { return false }
            let nameStart = lengthEnd + 1
            guard nameStart <= bytes.count,
                  nameLength <= bytes.count - nameStart else { return false }
            let suffixStart = nameStart + nameLength
            if AccessibilityChannel.passiveManifestDisplayName(for: pluginID) != pluginID {
                guard let title = identity["window_title"] as? String,
                      bytes[nameStart..<suffixStart].elementsEqual(title.utf8) else { return false }
            }
            let expectedSuffix = Array("|insert=\(insert)|plugin=\(pluginID)".utf8)
            return bytes[suffixStart...].elementsEqual(expectedSuffix)
        }

        guard let object = JSONInspector.parse(responseData) as? [String: Any],
              object["state"] as? String == "A",
              object["hc_schema"].flatMap(JSONInspector.number) == 2,
              object["operation"] as? String == "logic_plugins.get_host_parameter_manifest",
              exactBool(object["success"], true),
              exactBool(object["verified"], true),
              exactBool(object["complete"], true),
              exactBool(object["approved"], false),
              exactBool(object["write_qualified"], false),
              exactBool(object["write_attempted"], false),
              object["provider"] as? String == "controls_view_ax",
              object["build_fingerprint_source"] as? String == "caller_expected_unverified",
              let targetReference = nonEmptyString(object["target_ref"]),
              targetReference.hasPrefix("ins_"),
              let targetFingerprint = nonEmptyString(object["target_fingerprint"]),
              let targetIdentity = object["target_identity"] as? [String: Any],
              let targetTrackIndex = exactNonnegativeInt(targetIdentity["track_index"]),
              let targetInsert = exactNonnegativeInt(targetIdentity["insert"]),
              exactNonnegativeInt(targetIdentity["acquired_mixer_strip_index"]) != nil,
              targetIdentity["strip_binding_source"] as? String == "ax_unique_track_and_strip_name",
              let targetPluginID = targetIdentity["plugin_id"] as? String,
              nonEmptyString(targetPluginID) == targetPluginID,
              let pluginName = object["plugin_name"] as? String, nonEmptyString(pluginName) == pluginName,
              matchesPlugin(targetPluginID, pluginName, receipt: object),
              nonEmptyString(object["build_fingerprint"]) != nil,
              nonEmptyString(object["ui_signature_fingerprint"]) != nil,
              nonEmptyString(object["manifest_fingerprint"]) != nil,
              let parameters = object["parameters"] as? [[String: Any]],
              let rows = object["row_observations"] as? [[String: Any]], !rows.isEmpty,
              exactNonnegativeInt(object["parameter_count"]) == parameters.count,
              exactNonnegativeInt(object["row_observation_count"]) == rows.count,
              let declaredRefusedCount = exactNonnegativeInt(object["refused_row_count"]),
              let identity = object["identity_evidence"] as? [String: Any],
              targetFingerprintMatchesIdentity(targetFingerprint, trackIndex: targetTrackIndex,
                  insert: targetInsert, pluginID: targetPluginID, identity: identity),
              identity["plugin_name"] as? String == pluginName,
              identity["plugin_name_source"] as? String == "directWindowStaticText",
              nonEmptyString(identity["window_title"]) != nil,
              let directTexts = identity["direct_static_text_values"] as? [String],
              directTexts.contains(pluginName),
              object.keys.contains("canonical_plugin_identifier"),
              identity.keys.contains("canonical_plugin_identifier"),
              object["canonical_plugin_identifier"] is NSNull,
              identity["canonical_plugin_identifier"] is NSNull,
              identity.keys.contains("observed_window_ax_identifier"),
              nullableNonEmptyString(identity["observed_window_ax_identifier"])
        else { return false }

        let allowedRoles: Set<String> = ["AXSlider", "AXCheckBox", "AXPopUpButton", "AXRadioButton"]
        var parameterRows: [Int: (role: String, readable: Bool, label: String)] = [:]
        var refusedCount = 0

        for (position, row) in rows.enumerated() {
            guard exactNonnegativeInt(row["row_index"]) == position,
                  row.keys.contains("observed_label"), nullableString(row["observed_label"]),
                  let controlRoles = row["control_roles"] as? [String],
                  controlRoles.allSatisfy(allowedRoles.contains),
                  row.keys.contains("observed_raw_value"),
                  nullableObservedScalar(row["observed_raw_value"]),
                  row.keys.contains("value_description"), nullableString(row["value_description"]),
                  row.keys.contains("value_is_settable"), nullableBoolean(row["value_is_settable"]),
                  let classification = nonEmptyString(row["classification"])
            else { return false }
            guard controlRoles.count == 1 || row["observed_raw_value"] is NSNull else {
                return false
            }

            if classification.hasPrefix("parameter_readable_")
                || classification.hasPrefix("parameter_unreadable_") {
                let readable = classification.hasPrefix("parameter_readable_")
                let prefix = readable ? "parameter_readable_" : "parameter_unreadable_"
                let role = String(classification.dropFirst(prefix.count))
                guard allowedRoles.contains(role), controlRoles == [role],
                      let label = nonEmptyString(row["observed_label"]),
                      parameterRows[position] == nil else { return false }
                if readable {
                    guard !(row["observed_raw_value"] is NSNull)
                        || nonEmptyString(row["value_description"]) != nil else {
                        return false
                    }
                } else {
                    guard row["observed_raw_value"] is NSNull,
                          row["value_description"] is NSNull else {
                        return false
                    }
                }
                parameterRows[position] = (role, readable, label)
                continue
            }

            guard classification.hasPrefix("refused_") else { return false }
            refusedCount += 1
            switch classification {
            case "refused_no_control":
                guard controlRoles.isEmpty,
                      row["observed_raw_value"] is NSNull else { return false }
            case "refused_unpaired_label_and_control":
                guard controlRoles.count == 1 else { return false }
            case "refused_empty_label", "refused_placeholder_label", "refused_ambiguous_label":
                break
            default:
                let prefix = "refused_ambiguous_control_"
                guard classification.hasPrefix(prefix) else { return false }
                let roles = String(classification.dropFirst(prefix.count))
                    .split(separator: ",").map(String.init)
                guard roles.count > 1, roles == controlRoles,
                      roles.allSatisfy(allowedRoles.contains),
                      row["observed_raw_value"] is NSNull else { return false }
            }
        }

        guard refusedCount == declaredRefusedCount,
              parameterRows.count == parameters.count else { return false }
        var seenReferences = Set<String>()
        var seenIndices = Set<Int>()
        for parameter in parameters {
            guard let index = exactNonnegativeInt(parameter["index"]),
                  exactNonnegativeInt(parameter["page"]) == 0,
                  let reference = nonEmptyString(parameter["parameter_ref"]),
                  reference == "controls_view_row_\(index)",
                  seenReferences.insert(reference).inserted,
                  seenIndices.insert(index).inserted,
                  let name = nonEmptyString(parameter["name"]),
                  let role = nonEmptyString(parameter["control_role"]),
                  allowedRoles.contains(role),
                  let valueKind = nonEmptyString(parameter["value_kind"]),
                  let row = parameterRows[index], row.role == role,
                  parameterName(from: row.label) == name,
                  valueKind == (row.readable ? "normalizedReadbackOnly" : "unsupported")
            else { return false }
        }
        return seenIndices == Set(parameterRows.keys)
    }

    // The response protocol is conditional on the existing catalog's read method:
    // checkbox raw values are Boolean; native-slider raw values are finite numbers.
    // This does not independently qualify a native target or a whole-state snapshot.
    private static func pluginReadPosition(_ identity: [String: Any], reference: String) -> Double? {
        guard reference.hasPrefix("mix_") else { return identity["track_index"].flatMap(JSONInspector.number) }
        guard reference.count > 4, identity["track_index"] == nil,
              identity["strip_binding_source"] as? String == "ax_physical_mixer_strip",
              let index = identity["mixer_strip_index"].flatMap(JSONInspector.number),
              identity["acquired_mixer_strip_index"].flatMap(JSONInspector.number) == index else { return nil }
        return index
    }

    static let pluginsGetParamVerified = OperationOracle(
        custom: .pluginsGetParamVerified,
        reason: "The catalog determines the raw unit and Boolean-versus-number representation; a single fixed numeric constraint would reject supported checkboxes or admit a Boolean slider. This checks the single-parameter response contract, not independent native qualification.",
        independentReadbackDeferral: QualificationDeferral(code: .semanticValidatorUnavailable,
            detail: "The single-parameter response and paired host AX reads do not supply independent typed plugin-parameter readback")
    ) { responseData, _ in
        guard let object = JSONInspector.parse(responseData) as? [String: Any],
              object["state"] as? String == "A",
              object["hc_schema"].flatMap(JSONInspector.number) == 2,
              object["operation"] as? String == "logic_plugins.get_param_verified",
              object["parameter_read_status"] as? String == "read",
              object["observation_scope"] as? String == "current_insert_parameter",
              object["verify_source"] as? String == "ax_plugin_window",
              let write = object["write_attempted"], JSONInspector.isBoolean(write), (write as? Bool) == false,
              let success = object["success"], JSONInspector.isBoolean(success), (success as? Bool) == true,
              let verified = object["verified"], JSONInspector.isBoolean(verified), (verified as? Bool) == true,
              let reference = object["target_ref"] as? String, !reference.isEmpty,
              let fingerprint = object["target_fingerprint"] as? String, !fingerprint.isEmpty,
              let identity = object["target_identity"] as? [String: Any],
              let track = pluginReadPosition(identity, reference: reference), track >= 0, track.rounded() == track,
              let insert = identity["insert"].flatMap(JSONInspector.number), insert >= 0, insert.rounded() == insert,
              let pluginID = identity["plugin_id"] as? String,
              let param = object["param"] as? String,
              let entry = VerifiedPluginCatalog.productionEntryLookup(pluginID),
              let metadata = entry.parameters.first(where: {
                  $0.id == (VerifiedPluginCatalog.canonicalParamKey(pluginID: pluginID, alias: param)
                    ?? param.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
              }),
              object["raw_unit"] as? String == (metadata.readbackUnit ?? metadata.unit),
              let raw = object["observed_raw"], let display = object["observed_display"],
              let displayStatus = object["display_read_status"] as? String else { return false }
        if metadata.readbackMethod == "ax_controls_view_checkbox_value" {
            guard metadata.controlsViewControlRole == "AXCheckBox", JSONInspector.isBoolean(raw) else { return false }
        } else if let kind = ControlsViewParameterReader.kind(for: metadata) {
            switch kind {
            case .numericDisplay, .singleSliderDisplay, .sampleCount:
                guard let number = JSONInspector.number(of: raw), number.isFinite else { return false }
            case let .radioPair(off, on):
                guard JSONInspector.isBoolean(raw), let value = raw as? Bool,
                      display as? String == (value ? on : off) else { return false }
            case let .popupSelection(choices):
                guard let selected = raw as? String, choices.contains(selected),
                      display as? String == selected else { return false }
            case .popupCurrentValue:
                guard let selected = raw as? String,
                      !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      display as? String == selected else { return false }
            }
            guard displayStatus == "read", let text = display as? String, !text.isEmpty else { return false }
        } else {
            guard metadata.readbackMethod == "ax_slider_axvalue", metadata.axDescription != nil,
                  let number = JSONInspector.number(of: raw), number.isFinite else { return false }
        }
        switch displayStatus {
        case "read": return display is String
        case "absent", "unreadable", "malformed": return display is NSNull
        default: return false
        }
    }

    // Protocol-only: repeated B0 reads do not supply an independent hosted-state validator.
    static let pluginsPlanParameterChanges = OperationOracle(
        custom: .pluginsPlanParameterChanges,
        reason: "Requested-subset entries carry conditional Boolean/numeric before-values and exact deltas; flat constraints cannot check their correspondence. This checks the plan protocol, not native/provider qualification.",
        independentReadbackDeferral: QualificationDeferral(code: .semanticValidatorUnavailable,
            detail: "Parameter-plan bookends reuse the B0 host reader; no independent typed supported-subset readback is available")
    ) { responseData, _ in
        guard let object = JSONInspector.parse(responseData) as? [String: Any],
              object["state"] as? String == "A", object["hc_schema"].flatMap(JSONInspector.number) == 2,
              object["operation"] as? String == "logic_plugins.plan_parameter_changes",
              object["observation_scope"] as? String == "requested_supported_subset",
              let reference = object["target_ref"] as? String, !reference.isEmpty,
              let fingerprint = object["target_fingerprint"] as? String, !fingerprint.isEmpty,
              let identity = object["target_identity"] as? [String: Any],
              let plugin = identity["plugin_id"] as? String,
              let entries = object["entries"] as? [[String: Any]], !entries.isEmpty else { return false }
        for (key, expected) in [("success", true), ("verified", true), ("complete", true),
                                ("write_attempted", false), ("application_authorized", false), ("atomic_snapshot", false)] {
            guard let raw = object[key], JSONInspector.isBoolean(raw), (raw as? Bool) == expected else { return false }
        }
        var params = Set<String>()
        for entry in entries {
            guard let param = entry["param"] as? String, params.insert(param).inserted,
                  let metadata = VerifiedPluginCatalog.productionEntryLookup(plugin)?.parameters.first(where: { $0.id == param }),
                  entry["raw_unit"] as? String == metadata.unit,
                  let requested = entry["requested_value"].flatMap(JSONInspector.number), requested.isFinite,
                  let delta = entry["delta"].flatMap(JSONInspector.number), delta.isFinite,
                  let rawBefore = entry["observed_before"],
                  let original = entry["requested"] as? [String: Any], Set(original.keys) == ["param", "value", "unit"],
                  let observations = entry["read_observations"] as? [[String: Any]], observations.count == 2 else { return false }
            guard let alias = original["param"] as? String,
                  (VerifiedPluginCatalog.canonicalParamKey(pluginID: plugin, alias: alias)
                    ?? alias.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) == param,
                  let unit = original["unit"] as? String, let requestedRaw = original["value"] else { return false }
            let requestedFromInput: Double?
            if metadata.unit == "boolean", JSONInspector.isBoolean(requestedRaw), let flag = requestedRaw as? Bool {
                requestedFromInput = flag ? 1 : 0
            } else { requestedFromInput = JSONInspector.number(of: requestedRaw) }
            let percentAlias = plugin == "logic.stock.effect.compressor" && param == "threshold"
                && (metadata.acceptedUnits ?? []).contains(unit)
            guard requestedFromInput == requested, unit == metadata.unit || percentAlias else { return false }
            let before: Double
            if metadata.unit == "boolean" {
                guard JSONInspector.isBoolean(rawBefore), let flag = rawBefore as? Bool,
                      requested == 0 || requested == 1 else { return false }
                before = flag ? 1 : 0
            } else {
                guard let value = JSONInspector.number(of: rawBefore), value.isFinite else { return false }
                before = value
            }
            guard delta == requested - before,
                  entry["status"] as? String == (requested == before ? "unchanged" : "change") else { return false }
        }
        return true
    }

    static let pluginsGetParametersVerified = OperationOracle(
        custom: .pluginsGetParametersVerified,
        reason: "A list of any length whose rows each carry a name, a place, a control value and Logic's text, with places that run up without a gap in the order; flat constraints cannot check that.",
        independentReadbackDeferral: QualificationDeferral(code: .semanticValidatorUnavailable,
            detail: "The rows are Logic's own reports to the OSC surface; no second reader shows every parameter")
    ) { responseData, _ in
        guard let object = JSONInspector.parse(responseData) as? [String: Any], object["state"] as? String == "A",
              object["operation"] as? String == "logic_plugins.get_parameters_verified",
              object["verify_source"] as? String == "osc_echo", object["complete"] as? Bool == true,
              let write = object["write_attempted"], JSONInspector.isBoolean(write), (write as? Bool) == false,
              let rows = object["parameters"] as? [[String: Any]], !rows.isEmpty else { return false }
        var last = 0.0
        return rows.allSatisfy { row in
            guard let name = row["param"] as? String, !name.isEmpty, let position = JSONInspector.number(of: row["position"] ?? NSNull()),
                  position > last, let control = JSONInspector.number(of: row["control"] ?? NSNull()), (0...1).contains(control),
                  let display = row["display"] as? String, !display.isEmpty else { return false }
            last = position
            return true
        }
    }

    // Protocol validation only. Independent native/UI qualification is separate;
    // matching response fields alone cannot prove the physical hosted instance.
    static let pluginsGetChannelEQStateVerified = OperationOracle(
        custom: .pluginsGetChannelEQStateVerified,
        reason: "Eight ordered bands require raw numeric fields with actual host displays, Cut slope choices, Boolean band enables and explicit non-applicable fields. Plugin bypass is separate and conditional. This validates the declared non-atomic response contract, not independent native qualification.",
        independentReadbackDeferral: QualificationDeferral(code: .semanticValidatorUnavailable,
            detail: "The eight-band response and its host AX observations do not supply independent typed plugin-state readback")
    ) { responseData, _ in
        func boolean(_ value: Any?, _ expected: Bool) -> Bool {
            guard let value, JSONInspector.isBoolean(value) else { return false }
            return value as? Bool == expected
        }
        guard let object = JSONInspector.parse(responseData) as? [String: Any],
              object["hc_schema"].flatMap(JSONInspector.number) == 2,
              object["state"] as? String == "A", boolean(object["success"], true),
              boolean(object["verified"], true), boolean(object["write_attempted"], false),
              boolean(object["complete"], true), boolean(object["snapshot_atomic"], false),
              object["operation"] as? String == "logic_plugins.get_channel_eq_state_verified",
              object["observation_scope"] as? String == "current_insert_eight_band_raw_and_host_display",
              object["verify_source"] as? String == "ax_plugin_window",
              let reasons = object["partial_reasons"] as? [String], reasons.isEmpty,
              let reference = object["target_ref"] as? String, reference.hasPrefix("ins_") || reference.hasPrefix("mix_"), reference.count > 4,
              let fingerprint = object["target_fingerprint"] as? String, !fingerprint.isEmpty,
              let identity = object["target_identity"] as? [String: Any],
              identity["plugin_id"] as? String == "logic.stock.effect.channel_eq",
              let track = pluginReadPosition(identity, reference: reference), track >= 0, track.rounded() == track,
              let insert = identity["insert"].flatMap(JSONInspector.number), insert >= 0, insert.rounded() == insert,
              let bands = object["bands"] as? [[String: Any]], bands.count == 8 else { return false }
        func field(_ value: Any?, kind: String) -> Bool {
            guard let field = value as? [String: Any] else { return false }
            if kind == "not_applicable" {
                return field["read_status"] as? String == kind && field["observed_raw"] is NSNull
                    && field["raw_unit"] is NSNull && field["observed_display"] is NSNull
                    && field["display_read_status"] as? String == kind
            }
            guard field["read_status"] as? String == "read", field["raw_unit"] as? String == kind,
                  let raw = field["observed_raw"], let display = field["observed_display"] else { return false }
            if kind == "boolean" {
                return JSONInspector.isBoolean(raw) && display is NSNull
                    && field["display_read_status"] as? String == "absent"
            }
            guard let text = display as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  field["display_read_status"] as? String == "read" else { return false }
            if kind == "host_choice_text" { return raw as? String == text }
            return JSONInspector.number(of: raw)?.isFinite == true
        }
        let names = ["Low Cut", "Low Shelf", "Peak 1", "Peak 2", "Peak 3", "Peak 4", "High Shelf", "High Cut"]
        let roles = ["highPass", "lowShelf", "parametric1", "parametric2", "parametric3", "parametric4", "highShelf", "lowPass"]
        for (index, band) in bands.enumerated() {
            let cut = index == 0 || index == 7
            guard band["band"].flatMap(JSONInspector.number) == Double(index + 1),
                  band["name"] as? String == names[index], band["filter_role"] as? String == roles[index],
                  field(band["frequency"], kind: "raw_ax_value"), field(band["q"], kind: "raw_ax_value"),
                  field(band["enabled"], kind: "boolean"),
                  field(band["gain"], kind: cut ? "not_applicable" : "raw_ax_value"),
                  field(band["slope"], kind: cut ? "host_choice_text" : "not_applicable") else { return false }
        }
        guard let enabled = object["plugin_enabled"] as? [String: Any],
              let bypass = object["plugin_bypass"] as? [String: Any] else { return false }
        if enabled["read_status"] as? String == "read" {
            guard field(enabled, kind: "boolean"), field(bypass, kind: "boolean"),
                  let value = enabled["observed_raw"] as? Bool, let inverse = bypass["observed_raw"] as? Bool,
                  inverse != value, bypass["derived_from"] as? String == "host_plugin_enabled" else { return false }
        } else {
            let unavailable = ["absent", "ambiguous", "unreadable", "malformed", "unstable", "context_ended", "unknown"]
            guard let status = enabled["read_status"] as? String, unavailable.contains(status),
                  bypass["read_status"] as? String == status,
                  [enabled, bypass].allSatisfy({ $0["observed_raw"] is NSNull && $0["raw_unit"] is NSNull
                      && $0["observed_display"] is NSNull && $0["display_read_status"] as? String == status }) else { return false }
        }
        return true
    }

    // MARK: - project

    // ProjectDispatcher `case "is_running"` →
    // toolTextResult(isLogicProRunning() ? "true" : "false").
    static let projectIsRunning = OperationOracle(
        custom: .projectIsRunning,
        reason: """
            The whole body is a bare scalar literal — `true` or `false` — with \
            no key to address. A constraint on the root key path could only \
            restate "is a boolean", which the JSON type already implies; that \
            is a presence check wearing a value constraint's clothes. The real \
            contract is byte-exact: exactly one of two literals, so prose, an \
            envelope, a quoted "true", or `True` are all caught.
            """
    ) { responseData, _ in
        guard let text = String(data: responseData, encoding: .utf8) else { return false }
        return ["true", "false"].contains(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // AccessibilityChannel+Regions `defaultGetRegions` → RegionInventoryPayload.
    // complete/scope/reason are hardcoded honesty disclaimers: this read only
    // ever sees the visible arrange viewport, and it must never claim otherwise.
    static let projectGetRegions = OperationOracle(
        custom: .projectGetRegions,
        reason: """
            `complete` is CONDITIONAL, not invariant -- an earlier note here \
            said this read only ever sees the visible viewport, which is not \
            what the product does. The product emits \
            `scope: complete ? "whole_arrangement" : "visible_arrange_area"` \
            (`AccessibilityChannel+Regions.swift:53`) -- both branches are its \
            documented contract. The previous constraint list pinned only the \
            viewport-limited one, so a project whose regions all fit in view \
            failed the oracle for answering correctly. That includes the EMPTY \
            fixture this gate runs against, which is why the case could never \
            reach passed. Measured live: complete=true, \
            scope="whole_arrangement", reason absent, returned_count=0.
            """
    ) { responseData, _ in
        guard let response = JSONInspector.parse(responseData) as? [String: Any],
              let complete = response["complete"], JSONInspector.isBoolean(complete),
              let regions = response["regions"] as? [Any] else {
            return false
        }
        // `JSONInspector.number`, NOT `as? Int`. A review found the counterexample: on Darwin a
        // JSON boolean is a CFBoolean-backed NSNumber, so `as? Int` bridges `false` to 0 and
        // `returned_count: false` would agree with an empty array. The `.numericRange` constraint
        // this closure replaced went through `JSONInspector.number`, which rejects CFBooleans
        // outright -- so that payload was an old-reject/new-accept case, and the claim that this
        // change only tightened the grader was wrong until this line.
        guard let countValue = response["returned_count"],
              let count = JSONInspector.number(of: countValue),
              count >= 0, count <= 100_000,
              count == Double(regions.count) else {
            return false
        }
        // The product emits `[RegionInfo]`. An array carrying nulls or scalars is not a region
        // list, and "is an array" was the whole of the old check.
        guard regions.allSatisfy({ $0 is [String: Any] }) else { return false }

        let reason = response["reason"]
        if (complete as? NSNumber)?.boolValue == true {
            // A complete read covers the arrangement and has NO limitation to explain. The product
            // encodes `reason: nil`, which JSON omits, so a complete response that names one is
            // describing a limitation it also claims not to have.
            guard reason == nil || reason is NSNull else { return false }
            return response["scope"] as? String == "whole_arrangement"
        }
        // An incomplete read must name its scope AND say why it is limited.
        return response["scope"] as? String == "visible_arrange_area"
            && reason as? String == "logic_ax_viewport_only"
    }

    // ProjectExportPlannerModels `ProjectExportPlan` CodingKeys.
    // NOTE: unreachable under the current probe (empty params; the planner
    // requires `projects`/`project`/`path` and answers invalid_params).
    // execution_mode/next_safe_action are the plan's dry-run guarantees.
    static let projectExportPlan = OperationOracle(
        .projectExportPlan,
        strength: .shapeAndDomain,
        constraints: [
            .valueEquals(key: "schema", expected: .string("logic_pro_mcp_export_manifest.v1")),
            .valueEquals(key: "execution_mode", expected: .string("dry_run_only")),
            .anyOf([
                [
                    .valueEquals(key: "status", expected: .string("planned")),
                    .valueEquals(key: "next_safe_action", expected: .string("execute_export_run")),
                ],
                [
                    .valueEquals(key: "status", expected: .string("degraded")),
                    .valueEquals(key: "next_safe_action", expected: .string("none_terminal")),
                ],
            ]),
            .numericRange(key: "project_count", min: 0, max: 100_000),
            .typedField(key: "projects", type: .array),
        ]
    )

    // ProjectSessionAudit `AuditReport`. read_only:true is hardcoded and
    // load-bearing: the audit promises it touched nothing.
    static let projectAudit = OperationOracle(
        .projectAudit,
        strength: .shapeAndDomain,
        constraints: [
            .valueEquals(key: "schema", expected: .string("logic_pro_mcp_project_audit.v1")),
            .valueEquals(key: "read_only", expected: .bool(true)),
            .enumMember(key: "status", allowed: ["ok", "degraded", "failed"]),
            .numericRange(key: "project.track_count", min: 0, max: 10_000),
            .typedField(key: "findings", type: .array),
            .typedField(key: "evidence", type: .object),
        ]
    )

    // #965 SessionPopulationObservation `Report`. read_only:true is hardcoded
    // and load-bearing: the cache-only report navigates nothing. `overall.complete`
    // must be a real boolean and `tracks.coverage` one of the four coverage
    // states — a report that omits either has stopped saying what it could not
    // observe.
    // Shape checks for a read-only draft, not qualification of a future write adapter.
    static let projectPlanSessionRepair = OperationOracle(
        .projectPlanSessionRepair,
        strength: .shapeAndDomain,
        constraints: [
            .valueEquals(key: "schema", expected: .string(ProjectSessionAudit.sessionRepairPlanSchema)),
            .valueEquals(key: "read_only", expected: .bool(true)),
            .valueEquals(key: "requires_plan_confirmation", expected: .bool(true)),
            .typedField(key: "executable", type: .bool),
        ]
    )

    // #1688: the dry-run organize plan. Shape only; the plan is not compared with a live result.
    static let projectOrganizePlan = OperationOracle(
        .projectOrganizePlan,
        strength: .shapeAndDomain,
        constraints: [
            .valueEquals(key: "schema", expected: .string(SessionOrganizePlanner.schema)),
            // The plan says how it can be applied: on a copy, not at all, or by apply_session_repair.
            .enumMember(key: "execution_mode", allowed: ["dry_run_only", "no_live_changes", "apply_session_repair"]),
            .valueEquals(key: "write_attempted", expected: .bool(false)),
            .typedField(key: "steps", type: .array),
        ],
        independentReadbackDeferral: QualificationDeferral(code: .semanticValidatorUnavailable,
            detail: "The plan shape does not independently verify track eligibility, reference validity or move order.")
    )

    // #1906: a closed project file read without Logic. Shape only.
    static let projectOfflineRead = OperationOracle(
        .projectOfflineRead,
        strength: .shapeAndDomain,
        constraints: [
            .valueEquals(key: "success", expected: .bool(true)),
            .typedField(key: "path", type: .string),
            .typedField(key: "file_format", type: .number),
            .typedField(key: "editable_format", type: .bool),
            .valueEquals(key: "write_attempted", expected: .bool(false)),
            .typedField(key: "project", type: .object),
        ],
        independentReadbackDeferral: QualificationDeferral(code: .semanticValidatorUnavailable,
            detail: "The file reading is not compared with Logic's own display of the same project.")
    )

    static let projectTempoMode = SafeMutationOracle.oracle(
        .projectTempoMode,
        semantics: [
            .valueEquals(key: "write_attempted", expected: .bool(true)),
            .fieldsEqual(keyA: "requested", keyB: "observed"),
            .fieldsEqual(keyA: "initial", keyB: "inverse.mode"),
            .fieldsDiffer(keyA: "initial", keyB: "observed"),
            .valueEquals(key: "inverse.confirmed", expected: .bool(true)),
            .crossCheck(responseKey: "initial", readbackKey: "initial"),
            .crossCheck(responseKey: "observed", readbackKey: "observed"),
        ]
    )

    static let projectSetTempoEvent = SafeMutationOracle.oracle(
        .projectSetTempoEvent,
        semantics: [
            .valueEquals(key: "write_attempted", expected: .bool(true)),
            .fieldsEqual(keyA: "requested", keyB: "observed"),
            .numericRange(key: "requested", min: 5, max: 990),
            .nonEmptyArray(key: "inverse.events"),
            .arrayElements(key: "inverse.events", constraints: [
                .typedField(key: "position", type: .string),
                .numericRange(key: "tempo", min: 5, max: 990),
                .typedField(key: "smpte", type: .string),
            ]),
            .fieldsEqual(keyA: "initial", keyB: "inverse.bpm"),
            .fieldsDiffer(keyA: "initial", keyB: "observed"),
            .fieldsEqual(keyA: "position", keyB: "inverse.position"),
            .crossCheck(responseKey: "position", readbackKey: "position"),
            .crossCheck(responseKey: "initial", readbackKey: "initial"),
            .crossCheck(responseKey: "observed", readbackKey: "observed"),
            .crossCheck(responseKey: "inverse.events", readbackKey: "after"),
            .crossCheck(responseKey: "inverse.events", readbackKey: "expected"),
            .crossCheck(responseKey: "inverse.path", readbackKey: "path"),
            .crossCheck(responseKey: "inverse.generation", readbackKey: "generation"),
            .valueEquals(key: "inverse.confirmed", expected: .bool(true)),
        ]
    )

    // #1906: the edit's own receipt carries both Logic round trips' readback of the saved file.
    static let projectOfflineEdit = SafeMutationOracle.oracle(
        .projectOfflineEdit,
        semantics: [
            .valueEquals(key: "write_attempted", expected: .bool(true)),
            .typedField(key: "path", type: .string),
            .typedField(key: "expected", type: .object),
            .nonEmptyArray(key: "rounds"),
        ]
    )

    static let projectInspectSession = OperationOracle(
        .projectInspectSession,
        strength: .shapeAndDomain,
        constraints: [
            .valueEquals(key: "schema", expected: .string(SessionPopulationObservation.schema)),
            .valueEquals(key: "read_only", expected: .bool(true)),
            .typedField(key: "overall.complete", type: .bool),
            .enumMember(
                key: "tracks.coverage",
                allowed: SessionPopulationObservation.Coverage.allCases.map(\.rawValue)
            ),
        ]
    )

    // ProjectSessionAudit `CleanupPlanReport`. source_audit_schema binds the
    // plan to the audit schema it was derived from; requires_plan_confirmation
    // is the hardcoded promise that a plan is never self-applying.
    static let projectCleanupPlan = OperationOracle(
        .projectCleanupPlan,
        strength: .shapeAndDomain,
        constraints: [
            .valueEquals(
                key: "schema",
                expected: .string("logic_pro_mcp_project_cleanup_plan.v1")
            ),
            .valueEquals(
                key: "source_audit_schema",
                expected: .string("logic_pro_mcp_project_audit.v1")
            ),
            .valueEquals(key: "read_only", expected: .bool(true)),
            .valueEquals(key: "requires_plan_confirmation", expected: .bool(true)),
            .enumMember(key: "status", allowed: ["ok", "degraded", "failed"]),
            .typedField(key: "steps", type: .array),
        ]
    )

    // MARK: - audio

    // AudioAnalyzer.Result CodingKeys. NOTE: unreachable under the current
    // probe (empty params → unsafe_path failure body), but the oracle pins the
    // real success contract.
    static let audioAnalyzeFile = OperationOracle(
        .audioAnalyzeFile,
        strength: .shapeAndDomain,
        constraints: [
            .valueEquals(key: "schema", expected: .string("logic_pro_mcp_audio_analysis.v1")),
            .crossCheck(responseKey: "file_size_bytes", readbackKey: "file_size_bytes"),
            .crossCheck(responseKey: "frame_count", readbackKey: "frame_count"),
            // {pass, warn} only — NOT fail. AudioDispatcher sets
            // `isError: result.verification.status == .fail`, so a fail body
            // always arrives with isError and the runner classifies it
            // notQualified before this oracle is consulted. Accepting "fail"
            // could therefore only ever launder a failed analysis into a
            // semantic pass; a `warn` is a completed measurement with caveats,
            // a `fail` is not a measurement at all.
            .enumMember(key: "verification.status", allowed: ["pass", "warn"]),
            .typedField(key: "verification.reasons", type: .array),
            .typedField(key: "exists", type: .bool),
            .numericRange(key: "duration_seconds", min: 0, max: 86_400),
            .numericRange(key: "sample_rate", min: 0, max: 768_000),
            .numericRange(key: "channel_count", min: 0, max: 512),
            // dBFS is a negative-or-zero log scale; a positive peak from this
            // analyzer would mean the measurement, not the file, is wrong.
            .numericRange(key: "peak_dbfs", min: -200, max: 0),
            .numericRange(key: "silence_ratio", min: 0, max: 1),
        ]
    )

    // AudioDispatcher `spectralAnalysisResult` encodes SpectralAnalysisResult
    // unchanged. A complete extraction always has the default log-band grid;
    // AudioFeatureExtractionEngine.Config pins its centres to 20...20,000 Hz.
    // `levelConfidence` is deliberately the encoded field: it is the loudness
    // gate, not an invented statement about classifier certainty. The 0...1
    // domain check remains exactly as strict as the historical `confidence`
    // check; only the stale wire key is corrected.
    static let audioAnalyzeSpectrum = OperationOracle(
        .audioAnalyzeSpectrum,
        strength: .shapeAndDomain,
        constraints: [
            .typedField(key: "analysisRef", type: .string),
            .typedField(key: "artifactFingerprint", type: .string),
            .typedField(key: "sampleRate", type: .number),
            .typedField(key: "channelCount", type: .number),
            .typedField(key: "durationSeconds", type: .number),
            .typedField(key: "windowsAnalyzed", type: .number),
            .enumMember(
                key: "channelMode",
                allowed: ["mono", "stereo_energy_average", "multichannel_energy_average"]
            ),
            .valueEquals(key: "complete", expected: .bool(true)),
            .nonEmptyArray(key: "bands"),
            .numericRange(key: "bands.0.centerHz", min: 20, max: 20_000),
            .typedField(key: "bands.0.energyDb", type: .number),
            .typedField(key: "resonances", type: .array),
            .typedField(key: "frequencyPeaks", type: .array),
            .enumMember(key: "classification", allowed: ["vocal", "drums", "bass", "fullMix", "unknown"]),
            .numericRange(key: "levelConfidence", min: 0, max: 1),
        ]
    )

    // This standing shape/domain oracle checks compatible metadata. It does not
    // establish independent artifact hashes or numerical accuracy; generated
    // dispatcher fixtures cover those separately.
    static let audioCompareSpectra = OperationOracle(
        .audioCompareSpectra,
        strength: .shapeAndDomain,
        constraints: [
            .valueEquals(key: "before.complete", expected: .bool(true)),
            .valueEquals(key: "after.complete", expected: .bool(true)),
            .typedField(key: "before.artifactFingerprint", type: .string),
            .typedField(key: "after.artifactFingerprint", type: .string),
            .typedField(key: "before.sampleRate", type: .number),
            .fieldsEqual(keyA: "before.sampleRate", keyB: "after.sampleRate"),
            .typedField(key: "before.channelCount", type: .number),
            .fieldsEqual(keyA: "before.channelCount", keyB: "after.channelCount"),
            .enumMember(key: "before.channelMode", allowed: [
                "mono", "stereo_energy_average", "multichannel_energy_average",
            ]),
            .fieldsEqual(keyA: "before.channelMode", keyB: "after.channelMode"),
            .typedField(key: "before.analysisPolicy", type: .object),
            .fieldsEqual(keyA: "before.analysisPolicy", keyB: "after.analysisPolicy"),
            .typedField(key: "before.durationSeconds", type: .number),
            .typedField(key: "after.durationSeconds", type: .number),
            .typedField(key: "before.windowsAnalyzed", type: .number),
            .typedField(key: "after.windowsAnalyzed", type: .number),
            .typedField(key: "complete", type: .bool),
            .nonEmptyArray(key: "bands"),
            .numericRange(key: "bands.0.centerHz", min: 20, max: 20_000),
            .nonEmptyArray(key: "limitations"),
        ]
    )

    // AudioDispatcher `eqRecommendationResult` encodes EQBandRecommendation
    // directly. The default six-bands-per-octave grid keeps a detected
    // resonance's Q at or below 10; recommendEQ makes gainDb non-positive.
    static let audioRecommendEQ = OperationOracle(
        custom: .audioRecommendEQ,
        reason: """
            `EQRecommendationOutcome` has TWO success branches and the handler \
            returns both without `isError`: a recommendation, or a safe refusal \
            carrying a reason. `recommendEQ` declines on analysis_incomplete, \
            confidence_below_minimum, and source_classification_unknown -- it \
            measured, then judged the measurement insufficient to cut safely. \
            Declining IS the contract there, which is why it is not an error. \
            A `nonEmptyArray` constraint pins only the recommending branch and \
            fails the operation for behaving correctly; the constraint model \
            has no implication case, so the branch lives in the closure.
            """
    ) { responseData, _ in
        guard let response = JSONInspector.parse(responseData) as? [String: Any],
              let bands = response["bands"] as? [Any] else {
            return false
        }
        guard let first = bands.first else {
            // The refusal branch. It must NAME why it declined, and only with a reason the engine
            // can actually produce -- an empty band list with an invented excuse is not a safe
            // refusal, it is an unexplained one.
            let known = ["analysis_incomplete", "confidence_below_minimum", "source_classification_unknown"]
            guard let reason = response["reason"] as? String, known.contains(reason) else {
                return false
            }
            return true
        }
        // The recommending branch keeps every obligation the constraint list carried.
        guard let band = first as? [String: Any],
              let centerHz = JSONInspector.number(of: band["centerHz"] ?? NSNull()),
              centerHz >= 20, centerHz <= 20_000,
              JSONInspector.number(of: band["gainDb"] ?? NSNull()) != nil,
              let q = JSONInspector.number(of: band["q"] ?? NSNull()),
              q >= 0, q <= 10,
              band["reason"] as? String == "resonance_cut" else {
            return false
        }
        // A recommendation that also claims it could not recommend is contradicting itself.
        return response["reason"] == nil || response["reason"] is NSNull
    }

    // CompressorRecommendation: advice with a reason per setting, or why there is none; never both.
    static let audioRecommendCompressor = OperationOracle(
        custom: .audioRecommendCompressor,
        reason: "Two success branches, advice or a named refusal, and advice whose every row carries its unit and reason."
    ) { responseData, _ in
        guard let object = JSONInspector.parse(responseData) as? [String: Any], let changes = object["changes"] as? [[String: Any]],
              let analysis = object["analysis"] as? [String: Any],
              (analysis["artifactFingerprint"] as? String)?.hasPrefix("sha256:") == true else { return false }
        let refusal = object["noSafeRecommendation"] as? String
        guard !changes.isEmpty else { return refusal?.isEmpty == false }
        let expected: Set<String> = ["ratio", "threshold", "attack", "release", "makeup", "auto_gain", "auto_release"]
        return refusal == nil && Set(changes.compactMap { $0["param"] as? String }) == expected
            && changes.allSatisfy {
                $0["value"] != nil && !($0["value"] is NSNull) && ($0["unit"] as? String)?.isEmpty == false
                    && ($0["reason"] as? String)?.isEmpty == false
            }
    }

    // This pins getOutputVerified's response receipt only. The two menu marks are
    // same-host samples; Mixer resource labels are not independent typed-route evidence.
    static let mixerGetOutputVerified = OperationOracle(
        .mixerGetOutputVerified,
        strength: .shapeAndDomain,
        constraints: [
            .valueEquals(key: "state", expected: .string("A")),
            .valueEquals(key: "success", expected: .bool(true)),
            .valueEquals(key: "verified", expected: .bool(true)),
            .valueEquals(key: "operation", expected: .string("mixer.get_output_verified")),
            .valueEquals(key: "write_attempted", expected: .bool(false)),
            .valueEquals(key: "snapshot_atomic", expected: .bool(false)),
            .valueEquals(key: "verify_source", expected: .string("ax_output_menu_checkmark")),
            .valueEquals(key: "menu_custody_at_read", expected: .bool(true)),
            .valueEquals(key: "source_custody_after_cleanup", expected: .bool(true)),
            .valueEquals(key: "output_checkmark_reads_observed", expected: .number(2)),
            .valueEquals(key: "output_checkmark_reads_agree", expected: .bool(true)),
            .enumMember(key: "current_output.kind", allowed: ["bus", "physical", "stereo_output", "no_output"]),
        ],
        independentReadbackDeferral: QualificationDeferral(
            code: .semanticValidatorUnavailable,
            detail: "Two owned output-menu checkmarks are same-host observations; Mixer resource labels do not provide independent typed checked-route readback"
        )
    )

    // Same-host checked-send receipts pin response shape only, never independent graph credit.
    static let mixerGetSendDestinationVerified = OperationOracle(
        .mixerGetSendDestinationVerified,
        strength: .shapeAndDomain,
        constraints: [
            .valueEquals(key: "state", expected: .string("A")),
            .valueEquals(key: "success", expected: .bool(true)),
            .valueEquals(key: "verified", expected: .bool(true)),
            .valueEquals(key: "operation", expected: .string("mixer.get_send_destination_verified")),
            .valueEquals(key: "write_attempted", expected: .bool(false)),
            .valueEquals(key: "snapshot_atomic", expected: .bool(false)),
            .valueEquals(key: "verify_source", expected: .string("ax_send_menu_checkmark")),
            .valueEquals(key: "menu_custody_at_read", expected: .bool(true)),
            .valueEquals(key: "source_custody_after_cleanup", expected: .bool(true)),
            .valueEquals(key: "output_checkmark_reads_observed", expected: .number(2)),
            .valueEquals(key: "output_checkmark_reads_agree", expected: .bool(true)),
            .enumMember(key: "current_destination.kind", allowed: ["bus", "physical", "stereo_output"]),
        ],
        independentReadbackDeferral: QualificationDeferral(
            code: .semanticValidatorUnavailable,
            detail: "Two owned send-menu checkmarks are same-host observations, not independent typed endpoint or graph-edge readback"
        )
    )

    // AccessibilityChannel.sendBypassVerified's getter receipt only. The held checkbox and
    // checked route are same-host observations; raw resource witnesses are not independent
    // current bypass authority. The explicit deferral prevents this shape check granting credit.
    static let mixerGetSendBypassVerified = OperationOracle(
        .mixerGetSendBypassVerified,
        strength: .shapeAndDomain,
        constraints: [
            .valueEquals(key: "state", expected: .string("A")),
            .valueEquals(key: "success", expected: .bool(true)),
            .valueEquals(key: "verified", expected: .bool(true)),
            .valueEquals(key: "operation", expected: .string("mixer.get_send_bypass_verified")),
            .valueEquals(key: "write_attempted", expected: .bool(false)),
            .valueEquals(key: "snapshot_atomic", expected: .bool(false)),
            .valueEquals(key: "verify_source", expected: .string("ax_owned_send_checkbox")),
            .typedField(key: "send_ordinal", type: .number),
            .typedField(key: "before", type: .bool),
            .typedField(key: "bypassed", type: .bool),
            .fieldsEqual(keyA: "before", keyB: "bypassed"),
            .enumMember(key: "checked_destination.kind", allowed: ["bus", "physical", "stereo_output"]),
            .nonEmptyArray(key: "protected_nonrouting_titles"),
        ],
        independentReadbackDeferral: QualificationDeferral(
            code: .semanticValidatorUnavailable,
            detail: "The owned send-checkbox and checked-route receipt contains same-host observations, not an independent typed bypass readback"
        )
    )

    // AccessibilityChannel.getCheckedRoutingDestination's bus-only input receipt.
    // Like the output/send readers, these menu marks are same-host observations,
    // not independent endpoint or routing-graph evidence.
    static let mixerGetInputBusVerified = OperationOracle(
        .mixerGetInputBusVerified,
        strength: .shapeAndDomain,
        constraints: [
            .valueEquals(key: "state", expected: .string("A")),
            .valueEquals(key: "success", expected: .bool(true)),
            .valueEquals(key: "verified", expected: .bool(true)),
            .valueEquals(key: "operation", expected: .string("mixer.get_input_bus_verified")),
            .valueEquals(key: "write_attempted", expected: .bool(false)),
            .valueEquals(key: "snapshot_atomic", expected: .bool(false)),
            .valueEquals(key: "verify_source", expected: .string("ax_input_menu_checkmark")),
            .valueEquals(key: "menu_custody_at_read", expected: .bool(true)),
            .valueEquals(key: "source_custody_after_cleanup", expected: .bool(true)),
            .valueEquals(key: "output_checkmark_reads_observed", expected: .number(2)),
            .valueEquals(key: "output_checkmark_reads_agree", expected: .bool(true)),
            .valueEquals(key: "input_scope", expected: .string("bus_only")),
            .valueEquals(key: "current_input.kind", expected: .string("bus")),
            .numericRange(key: "current_input.number", min: 1, max: 256),
        ],
        independentReadbackDeferral: QualificationDeferral(
            code: .semanticValidatorUnavailable,
            detail: "Two owned input-menu checkmarks are same-host observations, not independent typed input endpoint or routing-graph readback"
        )
    )

    // MARK: - midi

    // CoreMIDIChannel `listMIDIPortsJSON` → {"sources":[String],
    // "destinations":[String]}. The legacy `logic://midi/ports` resource routes
    // the SAME midi.list_ports operation and serves the channel's message verbatim
    // (ResourceHandlers+StateReaders), so that source remains protocol-only. Live
    // qualification instead obtains the same typed shape from a separate, direct
    // CoreMIDI endpoint census in the qualification process.
    static let midiListPorts = OperationOracle(
        custom: .midiListPorts,
        reason: """
            The body has no constant-valued field (both keys are \
            environment-dependent string arrays), so no declarative VALUE \
            constraint exists, and the constraint model cannot bind two \
            payloads at once. HONEST SCOPE OF THIS CHECK: the readback resource \
            re-invokes the SAME midi.list_ports handler and serves its message \
            verbatim, so agreement proves same-handler echo and transport \
            consistency — it is NOT an independent readback and must not be \
            read as one. It still catches truncation, reordering, and \
            serialization damage between the two reads. Qualification may award \
            semantic credit only when this same comparison is bound to the \
            separately acquired host://coremidi/ports source.
            """,
        independentReadbackDeferral: QualificationDeferral(
            code: .semanticValidatorUnavailable,
            detail: "midi.list_ports and logic://midi/ports invoke the same handler; "
                + "agreement checks protocol consistency, not an independent MIDI port readback"
        )
    ) { responseData, readbackData in
        guard let response = JSONInspector.parse(responseData) as? [String: Any],
              let readback = JSONInspector.parse(readbackData) as? [String: Any] else {
            return false
        }
        // A degraded resource read answers {"message":…} or {"error":…}; that is
        // not an independent confirmation of the port lists.
        guard let responseSources = response["sources"] as? [String],
              let responseDestinations = response["destinations"] as? [String],
              let readbackSources = readback["sources"] as? [String],
              let readbackDestinations = readback["destinations"] as? [String] else {
            return false
        }
        return responseSources == readbackSources
            && responseDestinations == readbackDestinations
    }

    // Both scoped and unbound raw reads are partial. A reference issued by this same
    // observation does not supply independent semantic credit.
    static let midiReadRegionEvents = OperationOracle(
        custom: .midiReadRegionEvents,
        reason: "Exact observations also require a retained reference and the selected Event List cell and owner invariants.",
        independentReadbackDeferral: midiReadSelectedRegionEvents.independentReadbackDeferral
    ) { response, readback in
        guard let object = JSONInspector.parse(response) as? [String: Any],
              object["region_ref_scope"] as? String == "session_project" else { return false }
        return midiReadSelectedRegionEvents.custom?(response, readback) == true
    }


    static let midiReadSelectedRegionEvents = OperationOracle(
        custom: .midiReadSelectedRegionEvents,
        reason: "The State-B response contains nested region identity and per-cell union shapes, plus an end_bar >= start_bar relationship that flat constraints cannot express. This validates the partial observation protocol only.",
        independentReadbackDeferral: QualificationDeferral(
            code: .semanticValidatorUnavailable,
            detail: "The selected Arrange observation and Event List rows do not independently prove pane ownership, timing/PPQ, or complete traversal"
        )
    ) { responseData, _ in
        func exactBoolean(_ value: Any?, _ expected: Bool) -> Bool {
            guard let value, JSONInspector.isBoolean(value) else { return false }
            return (value as? NSNumber)?.boolValue == expected
        }
        func nonEmptyString(_ value: Any?) -> String? {
            guard let value = value as? String else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        func exactNonnegativeInt(_ value: Any?) -> Int? {
            guard let value, let integer = JSONInspector.integer(of: value), integer >= 0 else {
                return nil
            }
            return integer
        }
        func finiteNumber(_ value: Any?) -> Bool {
            guard let value, let number = JSONInspector.number(of: value) else { return false }
            return number.isFinite
        }

        guard let object = JSONInspector.parse(responseData) as? [String: Any],
              exactBoolean(object["success"], true),
              exactBoolean(object["verified"], false),
              object["state"] as? String == "B",
              nonEmptyString(object["event_list_item_count_text"]) != nil,
              nonEmptyString(object["event_list_region_path"]) != nil,
              exactBoolean(object["observed_rows_content_stable"], true),
              exactBoolean(object["canonical_notes_complete"], true) ||
              exactBoolean(object["canonical_notes_complete"], false),
              let attempted = object["write_attempted"] as? Bool,
              exactBoolean(object["write_attempted"], attempted),
              exactBoolean(object["row_selection_write_attempted"], attempted),
              exactBoolean(object["row_selection_restored"], true),
              object["region"] == nil,
              let region = object["selected_region_observation"] as? [String: Any],
              nonEmptyString(region["name"]) != nil,
              exactNonnegativeInt(region["track_index"]) != nil,
              let startBar = exactNonnegativeInt(region["start_bar"]), startBar > 0,
              let endBar = exactNonnegativeInt(region["end_bar"]), endBar >= startBar,
              nonEmptyString(region["kind"]) != nil,
              let rows = object["raw_rows"] as? [[String: Any]],
              let headers = object["live_header_titles"] as? [String],
              headers.allSatisfy({ nonEmptyString($0) != nil })
        else { return false }

        // Shape and internal consistency only. A reply is never its own independent verification.
        let complete = exactBoolean(object["canonical_notes_complete"], true)
        if complete {
            guard exactBoolean(object["event_list_owner_proven"], true),
                  object["reason"] as? String == "complete_note_observation",
                  EventListReadbackCollector.matchesNoteHeaders(headers),
                  let locale = object["logic_ui_locale"] as? String,
                  let noteStatus = AXLocalePolicy.eventListNoteStatus(locale: locale),
                  nonEmptyString(object["logic_build"]) != nil, nonEmptyString(object["logic_version"]) != nil,
                  object["meter"] as? String == "4/4", exactNonnegativeInt(object["ppq"]) == 960,
                  let origin = exactNonnegativeInt(object["origin_ticks_from_bar_one"]),
                  let count = object["event_list_item_count_text"] as? String,
                  SavedEventTiming.eventCountMatches(count, total: rows.count, locale: locale),
                  let notes = object["notes"] as? [[String: Any]],
                  notes.count == rows.count, headers.count == 8 else { return false }
            let grid: EventTimeConversion
            if rows.isEmpty {
                guard object["divisions_per_beat"] == nil else { return false }
                grid = .emptyRegion
            } else {
                guard let divisions = exactNonnegativeInt(object["divisions_per_beat"]),
                      divisions > 0, 960.isMultiple(of: divisions) else { return false }
                grid = .fixedMeter(beats: 4, divisions: Int64(divisions), ticks: Int64(960 / divisions))
            }
            func ticks(_ cell: [String: Any]?, position: Bool) -> Int? {
                guard let parts = cell?["group_slider_values"] as? [Any], parts.count == 4 else { return nil }
                let fields = parts.compactMap { exactNonnegativeInt($0).map { Int64($0) } }
                let raw = RawCell(valueDescription: nil, displayedGroup: fields)
                return grid.ticks(raw, position: position).flatMap { Int(exactly: $0) }
            }
            let unavailable = object["unavailable_event_flags"] as? [[String: Any]] ?? []
            if object["unavailable_event_flags"] != nil && unavailable.isEmpty { return false }
            var reported = 0
            for (index, pair) in zip(rows, notes).enumerated() {
                let (raw, note) = pair
                let missing = SavedEventTiming.flagColumns.filter { raw[$0] == nil }
                if !missing.isEmpty {
                    guard unavailable.indices.contains(reported),
                          exactNonnegativeInt(unavailable[reported]["row_index"]) == index,
                          unavailable[reported]["columns"] as? [String] == missing else { return false }
                    reported += 1
                }
                guard let row = raw as? [String: [String: Any]], SavedEventTiming.hasNoteColumns(Set(row.keys)),
                      row[AXLocalePolicy.eventListColumnStatus.canonical]?["value_description"] as? String == noteStatus,
                      let pitch = exactNonnegativeInt(note["pitch"]), pitch <= 127,
                      pitch == exactNonnegativeInt(row[AXLocalePolicy.eventListColumnNumber.canonical]?["slider_value"]),
                      let channel = exactNonnegativeInt(note["channel"]), (1...16).contains(channel),
                      channel == exactNonnegativeInt(row[AXLocalePolicy.eventListColumnChannel.canonical]?["slider_value"]),
                      let velocity = exactNonnegativeInt(note["velocity"]), (1...127).contains(velocity),
                      let text = row[AXLocalePolicy.eventListColumnValue.canonical]?["value_description"] as? String, Int(text) == velocity,
                      let start = ticks(row[AXLocalePolicy.eventListColumnPosition.canonical], position: true), start >= origin,
                      start - origin == exactNonnegativeInt(note["start_ticks"]),
                      let duration = ticks(row[AXLocalePolicy.eventListColumnLengthInfo.canonical], position: false), duration > 0,
                      duration <= Int.max - start, duration == exactNonnegativeInt(note["duration_ticks"])
                else { return false }
            }
            guard reported == unavailable.count else { return false }
        } else if object["notes"] != nil || object["reason"] as? String == "complete_note_observation" {
            return false
        }

        if exactBoolean(object["event_list_owner_proven"], true) {
            guard object["scope"] as? String == "selected_region_event_list_observation",
                  complete ||
                  object["reason"] as? String == "timing_and_traversal_unproven",
                  let scope = object["region_ref_scope"] as? String, ["observation_only", "session_project"].contains(scope),
                  let reference = object["region_ref"] as? String, reference.hasPrefix("rgn_"),
                  UUID(uuidString: String(reference.dropFirst(4))) != nil,
                  region["kind"] as? String == "midi",
                  region["name"] as? String == object["event_list_region_path"] as? String
            else { return false }
        } else {
            guard !attempted, exactBoolean(object["event_list_owner_proven"], false),
                  object["reason"] as? String == "identity_timing_and_traversal_unproven",
                  object["scope"] as? String == "selected_region_and_unbound_event_list_observation",
                  object["region_ref"] == nil, object["region_ref_scope"] == nil else { return false }
        }

        let allowedCellKeys: Set<String> = [
            "slider_value", "value_description", "group_slider_values",
        ]
        let emptyFlagCellColumns: Set<String> = ["L", "M"]
        for row in rows {
            guard !row.isEmpty else { return false }
            for (column, rawCell) in row {
                guard nonEmptyString(column) != nil,
                      let cell = rawCell as? [String: Any],
                      Set(cell.keys).isSubset(of: allowedCellKeys)
                else { return false }
                // The live Event List represents unset Lock/Mute flags as cells with no
                // value-bearing child. The serializer faithfully emits those two as `{}`;
                // an empty data-column cell remains a malformed observation.
                if cell.isEmpty {
                    guard emptyFlagCellColumns.contains(column) else { return false }
                    continue
                }
                if cell.keys.contains("slider_value"), !finiteNumber(cell["slider_value"]) {
                    return false
                }
                if cell.keys.contains("value_description"), cell["value_description"] as? String == nil {
                    return false
                }
                if cell.keys.contains("group_slider_values") {
                    guard let values = cell["group_slider_values"] as? [Any],
                          !values.isEmpty,
                          values.allSatisfy({ finiteNumber($0) })
                    else { return false }
                }
            }
        }
        return true
    }

    // MARK: - tracks

    // LibraryAccessor.Inventory and QualificationLibraryPanelReader.Snapshot share
    // {categories, presetsByCategory, currentCategory?, currentPreset?}. The legacy
    // cache resource is protocol-only; qualification uses a separate host AX census.
    static let tracksListLibrary = OperationOracle(
        custom: .tracksListLibrary,
        reason: """
            Compare the independently observed inventory exactly, including the \
            ordered Browser page and its truncation counts on Logic 13, or the \
            selected category and deepest selected preset in the column view.
            """,
        independentReadbackDeferral: QualificationDeferral(
            code: .semanticValidatorUnavailable,
            detail: "tracks.list_library and logic://library/inventory do not provide an "
                + "independent visible Library-panel readback"
        )
    ) { responseData, readbackData in
        func valid(_ snapshot: QualificationLibraryPanelReader.Snapshot) -> Bool {
            guard !snapshot.categories.isEmpty,
                  snapshot.categories.allSatisfy({ !$0.isEmpty }),
                  snapshot.presetsByCategory.keys.allSatisfy({ !$0.isEmpty }),
                  snapshot.presetsByCategory.values.flatMap({ $0 }).allSatisfy({ !$0.isEmpty })
            else { return false }
            if snapshot.categories == [AXLocalePolicy.browserMenuItem.canonical], snapshot.currentCategory == nil {
                guard let names = snapshot.presetsByCategory[AXLocalePolicy.browserMenuItem.canonical],
                      snapshot.currentPreset == nil, snapshot.presetsByCategory.count == 1,
                      !names.isEmpty, names.count <= 200,
                      names.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
                      snapshot.names_read == nil || snapshot.names_read == names.count else { return false }
                if snapshot.complete == false {
                    return (snapshot.rows_shown ?? 0) > names.count
                }
                return snapshot.rows_shown == nil || snapshot.rows_shown == names.count
            }
            guard snapshot.complete == nil, snapshot.rows_shown == nil, snapshot.names_read == nil else { return false }
            guard let currentCategory = snapshot.currentCategory else {
                return snapshot.presetsByCategory.isEmpty && snapshot.currentPreset == nil
            }
            guard !currentCategory.isEmpty,
                  snapshot.categories.filter({ $0 == currentCategory }).count == 1,
                  Set(snapshot.presetsByCategory.keys) == Set([currentCategory])
            else { return false }
            if let currentPreset = snapshot.currentPreset, currentPreset.isEmpty { return false }
            // A deep third column may own the selected leaf while the second column
            // contains its parent folders, so membership in that immediate list is not required.
            return true
        }

        let decoder = JSONDecoder()
        guard let response = try? decoder.decode(
            QualificationLibraryPanelReader.Snapshot.self,
            from: responseData
        ),
              let readback = try? decoder.decode(
                  QualificationLibraryPanelReader.Snapshot.self,
                  from: readbackData
              ),
              valid(response),
              valid(readback)
        else {
            return false
        }
        return response == readback
    }

    // AccessibilityChannel+Library `encodeLibraryRoot` →
    // {"source": <tag>, "root": LibraryRoot}. The probe sends empty params, so
    // the mode defaults to `disk`; a disk scan that throws silently falls back
    // to the live panel scan and re-tags the source, so both tags are legal.
    static let tracksScanLibrary = OperationOracle(
        .tracksScanLibrary,
        strength: .shapeAndDomain,
        constraints: [
            .enumMember(key: "source", allowed: ["disk", "panel"]),
            .typedField(key: "root", type: .object),
            .typedField(key: "root.categories", type: .array),
            .numericRange(key: "root.nodeCount", min: 0, max: 10_000_000),
            .numericRange(key: "root.leafCount", min: 0, max: 10_000_000),
            .numericRange(key: "root.folderCount", min: 0, max: 10_000_000),
            .numericRange(key: "root.scanDurationMs", min: 0, max: 3_600_000),
            .typedField(key: "root.selectionRestored", type: .bool),
        ]
    )

    // AccessibilityChannel+Library `ResolvePathResponse` (nils omitted).
    // NOTE: unreachable under the current probe (empty params → the dispatcher's
    // `path.isEmpty` gate answers invalid_params). The cold-cache success body
    // is {"exists":false,"reason":…}, so only `exists` is always present.
    static let tracksResolvePath = OperationOracle(
        custom: .tracksResolvePath,
        reason: """
            The success contract guarantees exactly one field — `exists: Bool` — \
            because ResolvePathResponse omits every nil. No constant-valued \
            field exists, and a constraint on `exists` could only restate its \
            type. The load-bearing semantics are CONDITIONAL: a hit must name \
            what it matched and how it was classified; a miss must say why. The \
            constraint model has no implication case, so the conditional lives \
            in the closure.
            """
    ) { responseData, _ in
        guard let response = JSONInspector.parse(responseData) as? [String: Any],
              let exists = response["exists"], JSONInspector.isBoolean(exists) else {
            return false
        }
        guard (exists as? NSNumber)?.boolValue == true else {
            // A miss must explain itself rather than answering a bare false.
            return (response["reason"] as? String)?.isEmpty == false
        }
        // A hit must name the matched path and classify the node it found.
        guard let matchedPath = response["matchedPath"] as? String,
              !matchedPath.isEmpty,
              let kind = response["kind"] as? String else {
            return false
        }
        // LibraryNodeKind raw values.
        return ["folder", "leaf", "truncated", "probeTimeout", "cycle"].contains(kind)
    }

    // AccessibilityChannel+Library `runLivePluginPresetScan` → PluginPresetCache.
    // schemaVersion/pluginName/pluginIdentifier/contentHash are hardcoded at the
    // encode site; measuredSubmenuOpenDelayMs echoes the settle delay, which the
    // dispatcher defaults to 250 when the probe omits it — an echo the oracle
    // pins so a handler that ignores the parameter is caught.
    static let tracksScanPluginPresets = OperationOracle(
        .tracksScanPluginPresets,
        strength: .shapeAndDomain,
        constraints: [
            .valueEquals(key: "schemaVersion", expected: .number(1)),
            .valueEquals(key: "pluginName", expected: .string("(focused-plugin)")),
            .valueEquals(key: "contentHash", expected: .string("(deferred)")),
            .valueEquals(key: "measuredSubmenuOpenDelayMs", expected: .number(250)),
            .typedField(key: "root", type: .object),
            .numericRange(key: "nodeCount", min: 0, max: 10_000_000),
            .numericRange(key: "leafCount", min: 0, max: 10_000_000),
            .numericRange(key: "scanDurationMs", min: 0, max: 3_600_000),
        ]
    )

    // MARK: - #373 Phase B1 — verified-write safe-mutation oracles

    // Each composes `SafeMutationOracle.verifiedEnvelope` (State A + verified +
    // success — the honest-contract proof the write was CONFIRMED) with the
    // operation's own semantic invariant, derived by READING the handler and
    // pinning what its `encodeStateA` extras actually emit. The envelope is
    // always FIRST, so no oracle asserts what changed before proving it was
    // verified.

    // mixer

    // AccessibilityChannel+Mixer `moveSlider` → encodeStateA(extras). `requested` is the request in the one
    // spelling of levels, `level_db` what Logic writes on that fader afterwards: different sources, and
    // State A only when they are the same.
    static let mixerSetVolume = SafeMutationOracle.oracle(
        .mixerSetVolume,
        semantics: [
            .valueEquals(key: "operation", expected: .string("mixer.set_volume")),
            .valueEquals(key: "control", expected: .string("volume")),
            .valueEquals(key: "verify_source", expected: .string("ax_slider")),
            .fieldsEqual(keyA: "requested", keyB: "level_db"),
        ]
    )

    // The same function for a pan knob: `observed_raw` is where it stands, `target_raw` the step nearest
    // to the request, and `observed` is at most half a step (1/126) from `requested`.
    static let mixerSetPan = SafeMutationOracle.oracle(
        .mixerSetPan,
        semantics: [
            .valueEquals(key: "operation", expected: .string("mixer.set_pan")),
            .valueEquals(key: "control", expected: .string("pan")),
            .valueEquals(key: "verify_source", expected: .string("ax_slider")),
            .fieldsEqual(keyA: "observed_raw", keyB: "target_raw"),
            .numericNear(keyA: "observed", keyB: "requested", within: .absolute(0.008)),
            .numericRange(key: "requested", min: -1, max: 1),
        ]
    )

    static let mixerSetMasterVolume = SafeMutationOracle.oracle(
        .mixerSetMasterVolume,
        semantics: [
            .valueEquals(key: "operation", expected: .string("mixer.set_master_volume")),
            .valueEquals(key: "verify_source", expected: .string("ax_slider")),
            .fieldsEqual(keyA: "requested", keyB: "level_db"),
        ]
    )

    // tracks

    // AccessibilityChannel+Tracks `defaultSelectTrack` → encodeStateA(base +
    // observed). base = {requested: index, selected: index}; State A merges
    // observed: index — so all THREE are the same input `index`, re-echoed. The
    // real verification is STRUCTURAL: the handler emits State A only in the
    // `.verified` switch case (the AX readback confirmed selection landed on the
    // requested track), so the ENVELOPE is the load-bearing proof. The
    // requested/selected/observed equalities are therefore ECHO-INTEGRITY (the
    // wire consistently carried the one index; a serialization that corrupted one
    // side is caught), NOT a request↔readback semantic pin — the payload carries
    // no independent readback value to pin. requested is domain-pinned.
    static let tracksSelect = SafeMutationOracle.oracle(
        .tracksSelect,
        semantics: [
            // Echo-integrity (same-source index), not a write-verification claim.
            .fieldsEqual(keyA: "requested", keyB: "observed"),
            .fieldsEqual(keyA: "selected", keyB: "observed"),
            .numericRange(key: "requested", min: 0, max: 100_000),
        ]
    )

    // AccessibilityChannel+Tracks `defaultRenameTrack` → encodeStateA(baseExtras
    // + observed + via). State A is reached ONLY when the AX read-back name equals
    // the requested name (`observed == truncatedName == requested`), so
    // requested==observed is the load-bearing invariant (both strings; the keys
    // are `requested`/`observed`, NOT `requested_name`/`observed_name` — pinned by
    // reading the handler). `via` records the write path; `track` the index.
    static let tracksRename = SafeMutationOracle.oracle(
        .tracksRename,
        semantics: [
            .fieldsEqual(keyA: "requested", keyB: "observed"),
            .typedField(key: "track", type: .number),
            .typedField(key: "via", type: .string),
        ]
    )

    static let tracksSetColorVerified = SafeMutationOracle.oracle(
        .tracksSetColorVerified,
        semantics: [
            .valueEquals(key: "source", expected: .string("saved_project")),
            .valueEquals(key: "saved", expected: .bool(true)),
            .typedField(key: "target_ref", type: .string),
            .typedField(key: "strip", type: .string),
            .integerMinimum(key: "color", min: 0),
            .fieldsEqual(keyA: "color", keyB: "observed_color"),
        ]
    )

    // #448: `defaultSortTracks` publishes State A only after a fresh complete
    // arrangement-rail read matches the caller's complete criterion-implied
    // `trk_` reference order AND the title read from the pressed menu leaf maps
    // back to that same criterion. A changed order is intentionally insufficient,
    // so these two equalities are the load-bearing response invariants.
    static let tracksSortVerified = SafeMutationOracle.oracle(
        .tracksSortVerified,
        semantics: [
            .valueEquals(key: "operation", expected: .string("track.sort_verified")),
            .enumMember(key: "criterion", allowed: TrackSortCriterion.allCases.map(\.rawValue)),
            .enumMember(key: "actuated_criterion", allowed: TrackSortCriterion.allCases.map(\.rawValue)),
            .fieldsEqual(keyA: "criterion", keyB: "actuated_criterion"),
            .typedField(key: "actuated_menu_item_label", type: .string),
            .fieldsEqual(keyA: "expected_order", keyB: "after_order"),
            .nonEmptyArray(key: "before_order"),
            .nonEmptyArray(key: "after_order"),
        ]
    )

    /// The `defaultSetTrackToggle` coordinate-free actuator rungs — the
    /// `action` a State-A toggle records as the path that actually landed the
    /// write (#106 / ADR-001: the former value-write / HID `mouse-click` rungs
    /// are removed). `no-op` = already at desired (toggle-from-read); `press` =
    /// AXPress on the checkbox; `keyboard-mute` / `keyboard-solo` /
    /// `keyboard-arm` = exclusive-select then a CGEvent key command. Pinned as a
    /// domain so a toggle claiming an unknown strategy is caught.
    static let trackToggleActions = [
        "no-op", "press", "keyboard-mute", "keyboard-solo", "keyboard-arm",
    ]

    // AccessibilityChannel+Tracks `defaultSetTrackToggle` (button "Mute") →
    // encodeStateA(baseExtras + observed + action). The handler emits
    // `observed: desired` — the SAME input value as `requested: desired` — so
    // requested==observed is ECHO-INTEGRITY, not a readback pin: the real readback
    // is STRUCTURAL (State A is reached only when `pollMatched` confirmed the AX
    // value equals `desired`), carried by the envelope. The NON-tautological
    // content is the constant `button` (which control), `verification_source` (how
    // it was read), and `action` (which write strategy landed — a genuine effect
    // record).
    static let tracksMute = SafeMutationOracle.oracle(
        .tracksMute,
        semantics: [
            .valueEquals(key: "button", expected: .string(AXLocalePolicy.trackMuteButton.canonical)),
            .valueEquals(key: "verification_source", expected: .string("ax_value")),
            .enumMember(key: "action", allowed: trackToggleActions),
            // Echo-integrity (same-source desired), not a write-verification claim.
            .fieldsEqual(keyA: "requested", keyB: "observed"),
            .typedField(key: "track", type: .number),
        ]
    )

    // AccessibilityChannel+Tracks `defaultSetTrackToggle` (button "Solo") — same
    // echo-integrity + genuine `action`/`button`/`verification_source` shape as mute.
    static let tracksSolo = SafeMutationOracle.oracle(
        .tracksSolo,
        semantics: [
            .valueEquals(key: "button", expected: .string(AXLocalePolicy.trackSoloButton.canonical)),
            .valueEquals(key: "verification_source", expected: .string("ax_value")),
            .enumMember(key: "action", allowed: trackToggleActions),
            // Echo-integrity (same-source desired), not a write-verification claim.
            .fieldsEqual(keyA: "requested", keyB: "observed"),
            .typedField(key: "track", type: .number),
        ]
    )

    // AccessibilityChannel+Tracks `defaultSetTrackToggle` (button "Record" — the
    // record-ARM checkbox; Logic labels the arm control "Record").
    static let tracksArm = SafeMutationOracle.oracle(
        .tracksArm,
        semantics: [
            .valueEquals(key: "button", expected: .string(AXLocalePolicy.trackRecordButton.canonical)),
            .valueEquals(key: "verification_source", expected: .string("ax_value")),
            .enumMember(key: "action", allowed: trackToggleActions),
            // Echo-integrity (same-source desired), not a write-verification claim.
            .fieldsEqual(keyA: "requested", keyB: "observed"),
            .typedField(key: "track", type: .number),
        ]
    )

    // AccessibilityChannel+Tracks `defaultSetTrackToggle` (button "Input Monitoring", #1693): State A
    // only after the pressed checkbox itself read the requested value, its header still named as asked.
    static let tracksSetInputMonitoring = SafeMutationOracle.oracle(
        .tracksSetInputMonitoring,
        semantics: [
            .valueEquals(key: "button", expected: .string(AXLocalePolicy.trackInputMonitoringButton.canonical)),
            .valueEquals(key: "verification_source", expected: .string("same_checkbox_reread")),
            // Press-only route: no key rung exists for this control.
            .enumMember(key: "action", allowed: ["press", "no-op"]),
            .fieldsEqual(keyA: "requested", keyB: "observed"),
            .typedField(key: "track", type: .number),
        ]
    )

    // TrackDispatcher `arm_only` → encodeStateA(armOnlyExtras(...)). arm_only's
    // whole effect is "disarm every OTHER track + arm the target". It reaches
    // State A only when the target arm is verified AND the disarm sweep left no
    // failures/uncertainties — the dispatcher passes armedSuccess:true with
    // failedDisarm:[] and unverifiedDisarm:[]. The MULTI-TRACK gate is pinned via
    // `.emptyArray` on both lists (FIX 4) so the sweep effect is checked, not just
    // the target arm. NOTE requested_enabled==observed_enabled and
    // armed==target_track are ECHO-INTEGRITY: observed_enabled is forwarded from
    // set_arm's `observed`, itself a re-echo of `desired` (see tracks.mute), and
    // armed/target_track are the same index — neither is an independent readback.
    // The genuine content is the op identity, armedSuccess, the always-arm intent
    // (requested_enabled:true), and the empty failure lists. verification_source
    // is NOT pinned — it is channel-dependent (forwarded from set_arm).
    static let tracksArmOnly = SafeMutationOracle.oracle(
        .tracksArmOnly,
        semantics: [
            .valueEquals(key: "operation", expected: .string("track.arm_only")),
            .valueEquals(key: "armedSuccess", expected: .bool(true)),
            .valueEquals(key: "requested_enabled", expected: .bool(true)),
            // Multi-track gate: the disarm sweep left nothing failed or unverified.
            .emptyArray(key: "failedDisarm"),
            .emptyArray(key: "unverifiedDisarm"),
            // Echo-integrity (forwarded/same-source), not a readback pin.
            .fieldsEqual(keyA: "requested_enabled", keyB: "observed_enabled"),
            .fieldsEqual(keyA: "armed", keyB: "target_track"),
        ]
    )

    // MCUChannel `executeAutomation` → encodeStateA(extras). BOTH State-A branches
    // (already-in-mode fast path, and the write path) emit function:"set_automation",
    // the requested `mode`, and `observed_mode` == requested mode (State A gates on
    // observedMode == requestedMode). The write-phase flags differ between the two
    // branches, so ONLY the common keys are pinned: the hardcoded function echo,
    // the legal mode domain, and the load-bearing mode==observed_mode agreement.
    static let tracksSetAutomation = SafeMutationOracle.oracle(
        .tracksSetAutomation,
        semantics: [
            .valueEquals(key: "function", expected: .string("set_automation")),
            .enumMember(key: "mode", allowed: ["read", "write", "touch", "latch", "trim"]),
            .fieldsEqual(keyA: "mode", keyB: "observed_mode"),
        ]
    )

    // AccessibilityChannel+PatchBrowser `setTrackInstrument`: State A only when the track itself shows the
    // requested patch, by its new name or by the Setting button of its channel strip.
    static let tracksSetInstrument = SafeMutationOracle.oracle(
        .tracksSetInstrument,
        semantics: [
            .enumMember(key: "verify_source", allowed: ["track_name", "channel_strip_setting"]),
            .fieldsEqual(keyA: "requested_patch_name", keyB: "observed_patch_name"),
        ]
    )

    // plugins

    // AccessibilityChannel+VerifiedPlugins `defaultSetParamVerified` →
    // encodeV2StateA(extras). HC v2 (the verified-plugin superset): the envelope
    // additionally carries `hc_schema:2`, pinned here. It has two measured,
    // mutually exclusive verified write planes. The slider plane retains its
    // unit/tolerance gate exactly; the Controls-view checkbox plane requires
    // genuine requested/observed Bool fields and its own same-surface sources.
    static let pluginsSetParamVerified = SafeMutationOracle.oracle(
        .pluginsSetParamVerified,
        semantics: [
            .valueEquals(key: "hc_schema", expected: .number(2)),
            .valueEquals(key: "operation", expected: .string("logic_plugins.set_param_verified")),
            .anyOf([
                [
                    .valueEquals(key: "channel", expected: .string("MCU")),
                    .valueEquals(key: "write_source", expected: .string("mcu_plugin_edit")),
                    .valueEquals(key: "verify_source", expected: .string("ax_plugin_window")),
                    .valueEquals(key: "write_attempted", expected: .bool(true)),
                    .valueEquals(key: "target_identity.insert_index", expected: .number(0)),
                    .valueEquals(key: "target_identity.plugin_id", expected: .string("logic.stock.effect.channel_eq")),
                    .valueEquals(key: "param", expected: .string("peak_1_gain")),
                    .valueEquals(key: "unit", expected: .string(MCUChannel.pluginUnit)),
                    .valueEquals(key: "selection_restored", expected: .bool(true)),
                    .crossCheck(responseKey: "target_identity", readbackKey: "target_identity"),
                    .crossCheck(responseKey: "param", readbackKey: "param"),
                    .crossCheck(responseKey: "observed_raw", readbackKey: "observed_raw"),
                    .mcuPluginBinding(key: "window_after"),
                ],
                [
                    .valueEquals(key: "write_source", expected: .string("ax_plugin_window")),
                    .valueEquals(key: "verify_source", expected: .string("ax_plugin_window")),
                    .valueEquals(key: "display_unit", expected: .string("%")),
                    .numericNear(
                        keyA: "observed_normalized",
                        keyB: "requested_normalized",
                        within: .field("tolerance")
                    ),
                ],
                [
                    .valueEquals(key: "write_source", expected: .string("ax_controls_view_checkbox")),
                    .valueEquals(key: "verify_source", expected: .string("ax_controls_view_checkbox")),
                    .typedField(key: "requested_boolean", type: .bool),
                    .typedField(key: "observed_boolean", type: .bool),
                    .fieldsEqual(keyA: "requested_boolean", keyB: "observed_boolean"),
                ],
            ]),
            .typedField(key: "target_identity", type: .object),
            .typedField(key: "param", type: .string),
        ]
    )

    // MARK: - #373 Phase B2 — transport safe-mutation oracles

    // Each composes `SafeMutationOracle.verifiedEnvelope` (State A + verified +
    // success) with the op's own invariant, derived by READING its dispatcher/
    // channel handler. The envelope is always FIRST, so no oracle asserts what
    // changed before proving it was verified.
    //
    // transport

    /// The control-bar click strategies a transport checkbox toggle records as the
    /// `action` that landed the write, from
    /// `AccessibilityChannel+Transport.controlBarClickStrategies`. The ADR-001
    /// coordinate ban reduced that ladder to AXPress/AXConfirm only — the former
    /// HID `mouse-click` rung was removed and no handler can emit it — so the domain
    /// is exactly `axpress`/`axconfirm`. Pinned as a closed set so a toggle claiming
    /// an unknown strategy (including a regression that re-introduces the banned
    /// mouse-click) is caught.
    static let controlBarClickActions = ["axpress", "axconfirm"]

    // TransportDispatcher `verifiedPlayResult` → encodeStateA. Every State-A branch
    // (from stopped, the post-write poll of `routeAndVerifyTransportCommand(.play)`;
    // already playing, Play on with the playhead moving; resumed from pause, the
    // play key then a moving playhead) emits `operation:"transport.play"`,
    // `verify_source:"transport_state"`, and an `observed_after` transportStateSummary
    // whose `isPlaying == true` (no branch reaches State A without a readback that
    // showed playback). `observed_after.isPlaying == true` is the GENUINE invariant — it
    // relates the AX transport readback to the operation's target semantics, NOT a
    // same-source echo. `write_attempted`/`poll_attempts` differ per branch and
    // are not pinned.
    static let transportPlay = SafeMutationOracle.oracle(
        .transportPlay,
        semantics: [
            .valueEquals(key: "operation", expected: .string("transport.play")),
            .valueEquals(key: "verify_source", expected: .string("transport_state")),
            .valueEquals(key: "observed_after.isPlaying", expected: .bool(true)),
        ]
    )

    // TransportDispatcher `handleVerifiedTransportCommand(.record)` — same paths as
    // play, but the State-A gate is `action.matches` = `isPlaying && isRecording`,
    // so the `observed_after` summary shows BOTH true. Both readback flags are
    // pinned (the genuine "recording confirmed" invariant); `observed_after` is an
    // independent AX read, so these are readback semantics, not echoes.
    static let transportRecord = SafeMutationOracle.oracle(
        .transportRecord,
        semantics: [
            .valueEquals(key: "operation", expected: .string("transport.record")),
            .valueEquals(key: "verify_source", expected: .string("transport_state")),
            .valueEquals(key: "observed_after.isPlaying", expected: .bool(true)),
            .valueEquals(key: "observed_after.isRecording", expected: .bool(true)),
        ]
    )

    // TransportDispatcher `verifiedStopResult` → encodeStateA. Its TWO State-A
    // branches diverge in shape: the already-stopped fast path emits
    // `verify_source:"transport_state"` + a nested `observed_after`/`observed_before`
    // transportStateSummary, while the post-write path (`stopObservedExtras`) emits
    // `verify_source:"ax_transport_state"` + FLAT `observed_isPlaying`/… keys. The
    // only universally-present values are the two hardcoded constants
    // `operation:"transport.stop"` and `requested_state:"stopped"`, plus
    // `verify_source` (one of two legal verified-stop provenances — pinned as an
    // enum so an unknown source is caught). The load-bearing "it actually stopped"
    // proof is STRUCTURAL: State A is reached only when the readback showed
    // not-playing/not-recording; the envelope carries that. (Like tracks.select /
    // tracks.set_automation, only the common keys are declaratively pinnable
    // because the two branches emit different readback keys.)
    static let transportStop = SafeMutationOracle.oracle(
        .transportStop,
        semantics: [
            .valueEquals(key: "operation", expected: .string("transport.stop")),
            .valueEquals(key: "requested_state", expected: .string("stopped")),
            .enumMember(key: "verify_source", allowed: ["transport_state", "ax_transport_state"]),
        ]
    )

    // TransportDispatcher `verifiedPauseResult` → encodeStateA. Its three State-A
    // branches (not playing, already paused, paused after the keystroke) emit the
    // SAME three constants: `operation:"transport.pause"`, `requested_state:"paused"`,
    // `verify_source:"transport_state"` (pause never uses the ax_transport_state
    // tag stop's write path does). Their readback keys differ (only the post-write
    // branch carries flat `observed_isPlaying`/`observed_position`), so — as with
    // stop — the pause confirmation (Play on, two equal playhead readings) is
    // structural (envelope), and only the shared constants are declaratively pinned.
    static let transportPause = SafeMutationOracle.oracle(
        .transportPause,
        semantics: [
            .valueEquals(key: "operation", expected: .string("transport.pause")),
            .valueEquals(key: "requested_state", expected: .string("paused")),
            .valueEquals(key: "verify_source", expected: .string("transport_state")),
        ]
    )

    // AccessibilityChannel+Transport `clickControlBarCheckbox` (Cycle) →
    // encodeStateA. State A is reached ONLY when the AX read-back value flipped
    // (`waitForControlBarCheckboxValue { $0 != before }`), and the envelope carries
    // `previous:before` + `observed:after` from TWO independent AX reads — so
    // `observed == !previous` (`.booleanFlipped`) is the GENUINE "the toggle
    // changed state" invariant, not a same-source echo. Plus the hardcoded
    // `button:"Cycle"` / `control:"Cycle"` identity and the click-strategy `action`: both fields
    // carry the operation's `reportAs` token in every language (b61bda6b), not Logic's label.
    // `semanticOracleAcceptsTheControlBarToggleReceipt` feeds it the receipt the channel emits.
    // Single State-A branch (the dispatcher does a bare `toolTextResult`, no
    // finalize), so the flip pair is universal here.
    static let transportToggleCycle = SafeMutationOracle.oracle(
        .transportToggleCycle,
        semantics: [
            .valueEquals(key: "button", expected: .string(AXLocalePolicy.cycleRangeLabel.canonical)),
            .valueEquals(key: "control", expected: .string(AXLocalePolicy.cycleRangeLabel.canonical)),
            .booleanFlipped(keyA: "observed", keyB: "previous"),
            .enumMember(key: "action", allowed: controlBarClickActions),
        ]
    )

    // AccessibilityChannel+Transport `clickControlBarCheckbox` (Count In) — same
    // single-branch flip shape as toggle_cycle; `button:"Count In"`,
    // `control:"Count In"`.
    static let transportToggleCountIn = SafeMutationOracle.oracle(
        .transportToggleCountIn,
        semantics: [
            .valueEquals(key: "button", expected: .string(AXLocalePolicy.transportCountInControl.canonical)),
            .valueEquals(key: "control", expected: .string(AXLocalePolicy.transportCountInControl.canonical)),
            .booleanFlipped(keyA: "observed", keyB: "previous"),
            .enumMember(key: "action", allowed: controlBarClickActions),
        ]
    )

    // AccessibilityChannel+Transport `defaultToggleAutopunch` → encodeStateA. Its
    // single State-A branch fires only when `after == requested == !before`, and
    // the envelope carries `previous:before` + `observed:after` — so
    // `observed == !previous` (`.booleanFlipped`) is the genuine flip. Plus the
    // hardcoded `operation:"transport.toggle_autopunch"`, `button:"Autopunch"`, and
    // `action:"axpress"` (autopunch uses AXPress exclusively, not the click-strategy
    // ladder). `control` is a locale LabelSet (`transportAutopunchControl.canonical`)
    // so it is not pinned.
    static let transportToggleAutopunch = SafeMutationOracle.oracle(
        .transportToggleAutopunch,
        semantics: [
            .valueEquals(key: "operation", expected: .string("transport.toggle_autopunch")),
            .valueEquals(key: "button", expected: .string(AXLocalePolicy.transportAutopunchControl.canonical)),
            .valueEquals(key: "action", expected: .string("axpress")),
            .booleanFlipped(keyA: "observed", keyB: "previous"),
        ]
    )

    // toggle_metronome is the one B2 toggle whose verified State A is NOT a single
    // shape. It routes `[.accessibility, .midiKeyCommands, .cgEvent]` and the
    // dispatcher RE-VERIFIES a send-only channel via `finalizeToggleMetronomeResult`
    // (an independent transport-state read). The reachable State-A shapes share NO
    // non-envelope key:
    //   * AX-verified (`clickControlBarCheckbox`): flip on `observed`/`previous`,
    //     plus `button:"Metronome"`/`control:"메트로놈 클릭"`/`action` — and NO
    //     `operation`/`verification_source`/`*_enabled`.
    //   * dispatcher-verified (the keycmd/cgEvent State B confirmed by finalize when
    //     the transport-state metronome flag flipped): flip on
    //     `observed_enabled`/`previous_enabled` + `verification_source:"transport_state"`
    //     — and the keycmd/cgEvent State B carries NO `button`/`control`/`action`
    //     (keycmd emits `operation`/`method`/`cc`; cgEvent emits `operation`/`method`).
    // So pinning `button`/`control`/`action` (or either flip pair) would FALSE-RED
    // the other genuine State A — e.g. an AX-control-absent, keycmd-bound setup in
    // the #284 matrix emits the dispatcher-verified shape, which has none of those
    // keys. The oracle therefore pins only the channel-independent verified envelope
    // (State A + verified + success). The "metronome actually toggled" proof is
    // STRUCTURAL, exactly as for transport.stop / transport.pause: EVERY path
    // reaches State A only on a CONFIRMED flip — AX via
    // `waitForControlBarCheckboxValue { $0 != before }`, dispatcher via
    // `beforeTransport.isMetronomeEnabled != afterTransport.isMetronomeEnabled` — so
    // a no-op is honest State B (or C) and the envelope rejects it. The dedicated
    // engine test proves the relaxed oracle accepts BOTH channel shapes yet still
    // rejects a no-op / failure, so it is not vacuous.
    static let transportToggleMetronome = SafeMutationOracle.oracle(
        .transportToggleMetronome,
        semantics: []
    )

    // AccessibilityChannel+Transport `defaultSetTempo` → encodeStateA. State A
    // needs the Tempo List's own reading within 0.0005 BPM of the request, pinned here
    // as `.numericNear`. `requested` is domain-pinned to Logic's 5..990 tempo range
    // (handler guard), and `via` names the control that was moved.
    static let transportSetTempo = SafeMutationOracle.oracle(
        .transportSetTempo,
        semantics: [
            .numericNear(keyA: "observed", keyB: "requested", within: .absolute(0.0005)),
            .numericRange(key: "requested", min: 5, max: 990),
            .enumMember(key: "via", allowed: ["none", "slider-increment", "tempo-list"]),
        ]
    )

    // TransportDispatcher `finalizeGotoPositionResult` → encodeStateA. State A is
    // reached ONLY when `!requested.contains(":") && observedTransport.position ==
    // requested`, where `requested` is the requested bar-position string and
    // `observed` is read from an INDEPENDENT `transport.get_state` AX read — so
    // `.fieldsEqual(requested, observed)` is a genuine request↔readback pin (the
    // playhead landed exactly where asked). Plus the hardcoded
    // `verification_source:"transport_state"` and the shape of the SMPTE echo.
    static let transportGotoPosition = SafeMutationOracle.oracle(
        .transportGotoPosition,
        semantics: [
            .valueEquals(key: "verification_source", expected: .string("transport_state")),
            .fieldsEqual(keyA: "requested", keyB: "observed"),
            .optionalTypedField(key: "observed_time_position", type: .string),
        ]
    )

    // MARK: - #373 Phase B2 — navigate safe-mutation oracles

    // NavigateDispatcher `goto_bar` routes `transport.goto_position` and runs the
    // SAME `finalizeGotoPositionResult` as transport.goto_position, so its State A
    // is identical: `requested == observed` playhead position (request↔readback)
    // plus `verification_source:"transport_state"`.
    static let navigateGotoBar = SafeMutationOracle.oracle(
        .navigateGotoBar,
        semantics: [
            .valueEquals(key: "verification_source", expected: .string("transport_state")),
            .fieldsEqual(keyA: "requested", keyB: "observed"),
            .optionalTypedField(key: "observed_time_position", type: .string),
        ]
    )

    // NavigateDispatcher `goto_marker` resolves the target marker from a fresh list read and
    // routes `transport.goto_position` with its `position`, then runs
    // `finalizeGotoPositionResult` — so the verified State A is the same
    // `requested == observed` (the marker's position landed on the playhead) plus
    // `verification_source:"transport_state"`. A non-canonical marker additionally
    // carries `marker_position_uncertain`/`marker_position_source` (merged by
    // `mergeMarkerUncertainty`); those are branch-dependent and NOT pinned so a
    // canonical-marker State A is not false-failed.
    static let navigateGotoMarker = SafeMutationOracle.oracle(
        .navigateGotoMarker,
        semantics: [
            .valueEquals(key: "verification_source", expected: .string("transport_state")),
            .fieldsEqual(keyA: "requested", keyB: "observed"),
            .optionalTypedField(key: "observed_time_position", type: .string),
        ]
    )

    // AccessibilityChannel.defaultCaptureMarkers publishes State A only after the
    // bound Marker List inventory and original UI are observed restored. An
    // already-open list performs no write; a temporarily opened list records an
    // attempted UI write. Empty inventories are valid. The normal getter after
    // the owned list closes need not expose those rows, so this pins the capture
    // receipt and does not invent an independent getter cross-check or live credit.
    static let navigateCaptureMarkers = SafeMutationOracle.oracle(
        .navigateCaptureMarkers,
        semantics: [
            .valueEquals(key: "operation", expected: .string("nav.capture_markers")),
            .valueEquals(key: "marker_source", expected: .string("ax_marker_list")),
            .valueEquals(key: "ui_restored", expected: .bool(true)),
            .typedField(key: "markers", type: .array),
            .booleanFlipped(keyA: "already_open", keyB: "write_attempted"),
        ]
    )

    // NavigateDispatcher `finalizeCreateMarkerResult` → encodeStateA. State A is
    // reached only when `afterMarkers.count > beforeMarkers.count` AND (for a named
    // create) `createdMarker.name == requestedName`. The load-bearing invariant is
    // `.fieldsEqual(requested_name, observed_marker_name)` — a genuine
    // request↔readback identity echo: `requested_name` is the input, and
    // `observed_marker_name` is read back from the INDEPENDENT `logic://markers`
    // enumeration after the create. Plus the hardcoded
    // `verification_source:"logic://markers"` (dispatcher) and
    // `operation:"nav.create_marker"` (channel) constants, and the shape of the
    // count-delta / new marker id. This models the NAMED create (the qualification
    // and primary path); an unnamed auto-create is a distinct name-less State-A
    // shape whose `requested_name` is absent, and the count-delta remains the
    // structural creation proof carried by the envelope.
    static let navigateCreateMarker = SafeMutationOracle.oracle(
        .navigateCreateMarker,
        semantics: [
            .valueEquals(key: "verification_source", expected: .string("logic://markers")),
            .valueEquals(key: "operation", expected: .string("nav.create_marker")),
            .fieldsEqual(keyA: "requested_name", keyB: "observed_marker_name"),
            .typedField(key: "observed_marker_id", type: .number),
            .typedField(key: "marker_count_after", type: .number),
            .typedField(key: "marker_count_before", type: .number),
        ]
    )

    // AccessibilityChannel+MarkerDelete `defaultDeleteMarker` is accessibility-only.
    // Its State-A gate is stronger than a count check: it reads the marker list
    // after the delete until two consecutive POSITION multisets settle. State A
    // requires a unique, canonically parsed target position; the expected pre-write
    // positions with one target-position instance removed; the observed positions
    // to equal that expectation; and the count to decrease by one. Each position
    // is length-prefixed before the entries are sorted and joined, so the envelope's
    // strings have unambiguous boundaries and can be checked against both counts.
    // The oracle binds that independently read-back multiset to the
    // request-derived expectation and independently requires the observed survivors
    // to exclude the target position. It ALSO cross-checks the reported multiset and
    // canonicality flag against the independent `logic://markers` resource read: a
    // self-consistent producer cannot substitute unrelated survivor fields. It also
    // rejects a claimed target POSITION that still appears in that independent
    // `data[]` readback. Name+index is not identity: Logic auto-renames generated
    // markers, so an absent name+index pair is forgeable and an honest delete of
    // "Marker 1" at index 0 is rejected when a survivor is renamed onto that pair.
    // A shared or synthetic target position is State B: a position occurrence can
    // disappear without identifying which marker it was.
    // Marker names remain only State-B diagnostics because Logic can renumber
    // auto-generated names after deletion. State A also requires Logic's own
    // Number of Items count, read independently of the table projections, to drop
    // by exactly one; those observed counts are pinned below so a producer cannot
    // certify State A without reporting the witness. Presence alone is not enough:
    // the pre-write witness must also equal the table's own pre-write inventory
    // size, and the post-write witness must be exactly one less than the pre-write
    // witness — otherwise a stale/wrong pre-write count plus a rebuild that omits
    // the target from the table's projections could certify a delete that never
    // happened.
    static let navigateDeleteMarker = SafeMutationOracle.oracle(
        .navigateDeleteMarker,
        semantics: [
            .valueEquals(key: "operation", expected: .string("nav.delete_marker")),
            .typedField(key: "requested_index", type: .number),
            .typedField(key: "target_name", type: .string),
            .typedField(key: "target_position", type: .string),
            .lengthPrefixedIdentityAtIndexEquals(entriesKey: "prewrite_marker_identities", indexKey: "requested_index", nameKey: "target_name", positionKey: "target_position"),
            .readbackArrayExcludesResponseIdentity(
                responsePositionKey: "target_position",
                readbackArrayKey: "data",
                readbackPositionKey: "position"
            ),
            .valueEquals(key: "target_position_unique", expected: .bool(true)),
            .valueEquals(key: "position_evidence_canonical", expected: .bool(true)),
            .typedField(key: "marker_count_before", type: .number),
            .valueEquals(key: "readback_settled", expected: .bool(true)),
            .typedField(key: "marker_count_after", type: .number),
            .typedField(key: "observed_marker_count_before", type: .number),
            .typedField(key: "observed_marker_count_after", type: .number),
            // The witness fields above were presence-only: any count pair could satisfy
            // typedField. A producer must additionally prove the two PRE-WRITE witnesses
            // agree (this independent count equals the table's own pre-write inventory
            // size) and that the independent AFTER count is exactly one less than the
            // independent BEFORE count — not merely present, not merely near.
            .fieldsEqual(keyA: "observed_marker_count_before", keyB: "marker_count_before"),
            .numericEqualsOffset(
                keyA: "observed_marker_count_after",
                keyB: "observed_marker_count_before",
                offset: -1
            ),
            .lengthPrefixedEntryCountEquals(
                key: "expected_survivor_position_multiset",
                countKey: "marker_count_before",
                offset: -1
            ),
            .lengthPrefixedEntryCountEquals(
                key: "observed_survivor_position_multiset",
                countKey: "marker_count_after",
                offset: 0
            ),
            .lengthPrefixedEntriesExclude(
                key: "observed_survivor_position_multiset",
                forbiddenEntryKey: "target_position"
            ),
            .fieldsEqual(
                keyA: "expected_survivor_position_multiset",
                keyB: "observed_survivor_position_multiset"
            ),
            .crossCheck(
                responseKey: "observed_survivor_position_multiset",
                readbackKey: "position_multiset"
            ),
            .crossCheck(
                responseKey: "position_evidence_canonical",
                readbackKey: "positions_canonical"
            ),
        ]
    )

    // AccessibilityChannel+Markers `defaultRenameMarker` → encodeStateA. Both
    // State-A branches (the already-named no-op path and the post-write path) emit
    // `operation:"nav.rename_marker"`, `requested_name` (input), and `observed_name`
    // read back from the marker-list enumeration; State A is reached only when
    // `observed_name == requested_name`, so `.fieldsEqual(requested_name,
    // observed_name)` is the genuine request↔readback rename proof. `previous_name`
    // (the pre-rename label) and `index` are shape-pinned. `write_attempted` differs
    // per branch and is not pinned.
    static let navigateRenameMarker = SafeMutationOracle.oracle(
        .navigateRenameMarker,
        semantics: [
            .valueEquals(key: "operation", expected: .string("nav.rename_marker")),
            .fieldsEqual(keyA: "requested_name", keyB: "observed_name"),
            .typedField(key: "index", type: .number),
            .typedField(key: "previous_name", type: .string),
        ]
    )

    // AccessibilityChannel+Transport `defaultSetZoomLevel` (the AX arrange
    // Horizontal-Zoom slider) → encodeStateA, reached via NavigateDispatcher
    // `set_zoom` for in/out/numeric levels (fit routes to the send-only
    // zoom_to_fit). State A gates on `abs(after − target) < 0.02` where `target =
    // (level−1)/9` and `observed:after` is the slider AX read — pinned as
    // `.numericNear(observed, requested, 0.02)`, a genuine request↔readback bound
    // (`requested` carries the computed target). Plus the hardcoded
    // `operation:"nav.set_zoom"`, `axis:"horizontal"`, `verify_source:"ax_zoom_slider"`
    // constants and the 1..10 `level` domain.
    static let navigateSetZoom = SafeMutationOracle.oracle(
        .navigateSetZoom,
        semantics: [
            .valueEquals(key: "operation", expected: .string("nav.set_zoom")),
            .valueEquals(key: "axis", expected: .string("horizontal")),
            .valueEquals(key: "verify_source", expected: .string("ax_zoom_slider")),
            .numericNear(keyA: "observed", keyB: "requested", within: .absolute(0.02)),
            .numericRange(key: "level", min: 1, max: 10),
        ]
    )

    // MARK: - #373 Phase B3 — project safe-mutation oracles

    // Each composes `SafeMutationOracle.verifiedEnvelope` (State A + verified +
    // success) with the op's own invariant, derived by READING its dispatcher/
    // channel handler. The envelope is always FIRST, so no oracle asserts what
    // changed before proving it was verified.
    //
    // project

    // AccessibilityChannel `saveProject` (one route, one command by path). State A is reached ONLY when the `.logicx` package mtime
    // advanced and Logic shows no unsaved changes, which requires a non-empty
    // `document_path` and a readable `observed_mtime` — so those are present in
    // every State A. `verify_source:"file_mtime"` is the hardcoded honest-read
    // marker (the mtime advance IS the verification), and `operation`/`method` are
    // the fixed provenance. The "it actually saved" proof is STRUCTURAL — the
    // handler only reaches State A on a real mtime advance — so, like
    // transport.stop, the envelope + the provenance constants are the pin.
    static let projectSave = SafeMutationOracle.oracle(
        .projectSave,
        semantics: [
            .valueEquals(key: "operation", expected: .string("project.save")),
            .valueEquals(key: "method", expected: .string("apple_event")),
            .valueEquals(key: "verify_source", expected: .string("file_mtime")),
            .typedField(key: "document_path", type: .string),
            .typedField(key: "observed_mtime", type: .string),
        ]
    )

    // State A is reached only when the named project is no longer open.
    static let projectClose = SafeMutationOracle.oracle(
        .projectClose,
        semantics: [
            .valueEquals(key: "operation", expected: .string("project.close")),
            .valueEquals(key: "method", expected: .string("apple_event")),
            .typedField(key: "document_path", type: .string),
            .typedField(key: "still_open", type: .array),
        ]
    )

    // State A is reached only when the process that was asked to quit is gone.
    static let projectQuit = SafeMutationOracle.oracle(
        .projectQuit,
        semantics: [
            .valueEquals(key: "operation", expected: .string("project.quit")),
            .valueEquals(key: "process_gone", expected: .bool(true)),
        ]
    )

    // save_as is the one B3 project op whose verified State A is NOT a single
    // shape. Its chain is [.accessibility, .appleScript] and BOTH channels reach a
    // genuine State A with DISJOINT non-envelope keys:
    //   * AX-dialog (`AccessibilityChannel.saveAsViaAXDialog`): `requested`,
    //     `observed` (the on-disk path confirmed by FileManager.fileExists), and
    //     `via` ∈ {"save-dialog","save-dialog-with-ext","save-dialog-in-folder"} — and NO `operation`/
    //     `method`/`path`.
    //   * AppleScript (`wrapSaveAsResult`): `operation:"project.save_as"`,
    //     `method:"applescript"`, `path`, `observed` (the confirmed package path),
    //     `observed_mtime` — and NO `requested`/`via`.
    // The requested-side key differs (`requested` vs `path`) and the only shared
    // non-envelope key is `observed` (an environment-dependent path string with no
    // constant), so pinning either shape's keys would FALSE-RED the other genuine
    // State A. The oracle therefore pins only the channel-independent verified
    // envelope (State A + verified + success), exactly as toggle_metronome /
    // transport.stop do when their branches share no key. The "the file was
    // actually written" proof is STRUCTURAL: EVERY path reaches State A only after
    // confirming the package on disk (AX: FileManager.fileExists; AppleScript: mtime
    // advance), so a save that did not write is honest State B/C and the envelope
    // rejects it. The dedicated engine test proves the oracle accepts BOTH channel
    // shapes yet still rejects a State B / State C, so it is not vacuous.
    static let projectSaveAs = SafeMutationOracle.oracle(
        .projectSaveAs,
        semantics: []
    )

    // MARK: - #373 Phase B3 — tracks safe-mutation oracles

    // AccessibilityChannel+Tracks `verifyTrackCreation` → encodeStateA (chain
    // [.accessibility, …]; the fallbacks are send-only State B, so this is the ONLY
    // State-A shape). State A is reached ONLY when the live AX track-header count
    // INCREASED (`currentCount > beforeCount`), so `observed_delta` (= after −
    // before) is ≥ 1 — the genuine "a new track is present" invariant, pinned as a
    // `.numericRange(min: 1)`. `requested_delta:1` is the create intent,
    // `verification_source:"track_count_delta"` is how it was verified, and
    // `track_type_verification_source:"observed_header"` records that the type
    // came from the newly observed header rather than from the requested menu
    // item.
    //
    // #766 — `observed_track_type` was pinned here as "the PER-OP discriminator", and it
    // discriminated nothing. Measured 2026-09-04: the header aggregate carries identical type
    // tokens for every track, because the Input Monitoring button's help names an audio track and
    // a software instrument track in the same sentence, so the classifier answered `audio` for all
    // four operations. Three of these four oracles could not pass against live Logic, and nothing
    // reported that because no live qualification run had exercised them — the unit fixtures hand
    // the oracle a canned response carrying the value the product cannot produce.
    //
    // The first fix here moved the pin to `requested_track_type`, and an outside review showed that
    // is worse rather than better: that field is `expectedTrackType.rawValue`, assigned from the
    // argument BEFORE anything is verified, so pinning it checks that the handler echoed its own
    // input. A response claiming `requested_track_type:"audio"` alongside
    // `observed_track_type:"drummer"` would have passed.
    //
    // So there is no per-op pin. With the type unreadable from the header there is nothing in this
    // response that distinguishes one create from another, and saying so is the honest state:
    // these four oracles check that A track was created and that the envelope is well formed, not
    // WHICH kind. Both fields are pinned as typed fields so a missing one is still caught.
    //
    // 2026-09-09: the channel-strip read now exists, and it does NOT restore a full discriminator.
    // An input slot marks audio and the external-MIDI shape marks external MIDI, but a DRUMMER strip
    // is identical to a software instrument's — same `MIDI Effect slot`, differing only in the
    // plug-in loaded — so that case reports a family and `observed_track_type` stays `unknown`. The
    // per-op pin therefore stays on `requested_track_type`.
    //
    // What did change is the PROVENANCE field, which now carries one of three tokens instead of the
    // single constant this pinned. Leaving `valueEquals(observed_header)` here would have made live
    // qualification reject the feature's own successful outputs — the read succeeds, the source says
    // so, and the oracle calls it malformed. Found by review 2026-09-09; the ticket's "three call
    // sites, all enumerated" had missed this consumer entirely.
    private static func createTrackSemantics() -> [OracleConstraint] {
        [
            .valueEquals(key: "requested_delta", expected: .number(1)),
            .valueEquals(key: "verification_source", expected: .string("track_count_delta")),
            .enumMember(key: "track_type_verification_source", allowed: [
                "observed_header",
                "inspector_channel_strip",
                "inspector_channel_strip_instrument_family",
            ]),
            .typedField(key: "requested_track_type", type: .string),
            .typedField(key: "type_verified", type: .bool),
            .typedField(key: "observed_track_type", type: .string),
            .numericRange(key: "observed_delta", min: 1, max: 10_000),
            .typedField(key: "track_count_before", type: .number),
            .typedField(key: "track_count_after", type: .number),
            .typedField(key: "observed_track_index", type: .number),
        ]
    }

    // TrackDispatcher `create_audio` → AccessibilityChannel.createTrackViaMenu with
    // expectedTrackType `.audio` (TrackType.audio.rawValue == "audio").
    static let tracksCreateAudio = SafeMutationOracle.oracle(
        .tracksCreateAudio,
        semantics: createTrackSemantics()
    )

    // create_instrument → expectedTrackType `.softwareInstrument`
    // (TrackType.softwareInstrument.rawValue == "software_instrument").
    static let tracksCreateInstrument = SafeMutationOracle.oracle(
        .tracksCreateInstrument,
        semantics: createTrackSemantics()
    )

    // create_drummer → expectedTrackType `.drummer` (rawValue == "drummer").
    static let tracksCreateDrummer = SafeMutationOracle.oracle(
        .tracksCreateDrummer,
        semantics: createTrackSemantics()
    )

    // create_external_midi → expectedTrackType `.externalMIDI`
    // (TrackType.externalMIDI.rawValue == "external_midi").
    static let tracksCreateExternalMIDI = SafeMutationOracle.oracle(
        .tracksCreateExternalMIDI,
        semantics: createTrackSemantics()
    )

    // AccessibilityChannel+Tracks `defaultDeleteTrack` → encodeStateA (chain [.accessibility]).
    // State A is reached ONLY when the names in order show that exactly the requested track went (for
    // an open track stack: it and the tracks right below it), so `observed_delta` (= after − before)
    // is ≤ −1, `verify_source` names that proof and `deleted_tracks` lists the names.
    static let tracksDelete = SafeMutationOracle.oracle(
        .tracksDelete,
        semantics: [
            .valueEquals(key: "requested_delta", expected: .number(-1)),
            .numericRange(key: "observed_delta", min: -10_000, max: -1),
            .typedField(key: "track_count_before", type: .number),
            .typedField(key: "track_count_after", type: .number),
            .valueEquals(key: "verify_source", expected: .string("track_names_in_order")),
        ]
    )

    // TrackDispatcher+RecordSequence `verifyRecordSequenceImport` verified payload.
    // NOTE — this op is DELIBERATELY NOT built through `SafeMutationOracle.oracle`:
    // its verified success is hand-assembled via `jsonToolTextResult` and carries
    // `success:true` + `verified:true` but NO `state:"A"` field (it does not call
    // `HonestContract.encodeStateA`). Pinning `state:"A"` would encode a shape the
    // handler never emits, so this oracle pins `success` + `verified` directly as
    // the verified-write proof. The load-bearing semantic is the REGION READBACK
    // match: State A (`.verified`) is reached only when the AX region read back on
    // the created track has `startBar == expected_start_bar` (hardcoded 1) AND
    // `endBar == expected_end_bar`, so `.fieldsEqual(start_bar, expected_start_bar)`
    // + `.fieldsEqual(end_bar, expected_end_bar)` are the genuine "the notes landed
    // in the right region envelope" invariants (start/end are read back, the
    // expected_* are computed). `.fieldsEqual(target_track_index, created_track)`
    // pins that the verified region is on the just-created track, `method:"smf_import"`
    // is the fixed provenance, and `verify_source` is one of the two legal region
    // readback provenances.
    static let tracksRecordSequence = OperationOracle(
        .tracksRecordSequence,
        strength: .shapeAndDomain,
        constraints: [
            .valueEquals(key: "success", expected: .bool(true)),
            .valueEquals(key: "verified", expected: .bool(true)),
            .valueEquals(key: "method", expected: .string("smf_import")),
            .valueEquals(key: "expected_start_bar", expected: .number(1)),
            .fieldsEqual(keyA: "start_bar", keyB: "expected_start_bar"),
            .fieldsEqual(keyA: "end_bar", keyB: "expected_end_bar"),
            .fieldsEqual(keyA: "target_track_index", keyB: "created_track"),
            .enumMember(key: "verify_source", allowed: ["ax_region_delta", "ax_region_readback"]),
            .typedField(key: "note_count", type: .number),
            .typedField(key: "region_name", type: .string),
        ]
    )

    // MARK: - #373 Phase B3 — system safe-mutation oracles

    // SagaWire `storedOutcome(plan:outcome:)` → encodeStateA ONLY when
    // `outcome.state == .completed` (every other saga state maps to State B or C),
    // so `saga_state:"completed"` is exactly correlated with the State-A envelope
    // and is the load-bearing "the saga actually completed" invariant. `duplicate`
    // is NOT pinned: a replayed completion (`duplicateOutcome`) is still a genuine
    // State A with `duplicate:true`. `journal_scope`/`journal_survives_process_restart`
    // are the hardcoded session-journal honesty markers (SagaWire.sessionFields —
    // the same constants system.saga_preflight/saga_status pin). `steps` /
    // `state_history` carry the executed plan.
    static let systemSagaExecute = SafeMutationOracle.oracle(
        .systemSagaExecute,
        semantics: [
            .valueEquals(key: "journal_scope", expected: .string("session")),
            .valueEquals(key: "journal_survives_process_restart", expected: .bool(false)),
            .valueEquals(key: "saga_state", expected: .string("completed")),
            .typedField(key: "idempotency_key", type: .string),
            .typedField(key: "steps", type: .array),
            .typedField(key: "state_history", type: .array),
        ]
    )

    // Retained Mixer-view plans and independently observed names-only no-change
    // goals use the existing session journal. This receipt oracle does not qualify generic Saga view steps,
    // routing/naming repairs, independent host getters, or native execution.
    static let projectApplySessionRepair = SafeMutationOracle.oracle(
        .projectApplySessionRepair,
        semantics: [
            .valueEquals(key: "journal_scope", expected: .string("session")),
            .valueEquals(key: "journal_survives_process_restart", expected: .bool(false)),
            .valueEquals(key: "saga_state", expected: .string("completed")),
            .typedField(key: "plan_id", type: .string),
            .typedField(key: "digest", type: .string),
            .typedField(key: "idempotency_key", type: .string),
            .anyOf([
                [.nonEmptyArray(key: "steps")],
                [
                    .emptyArray(key: "steps"),
                    .valueEquals(key: "write_attempted", expected: .bool(false)),
                    .valueEquals(key: "writes_performed", expected: .number(0)),
                    .nonEmptyArray(key: "goal_evidence"),
                    .arrayElements(key: "goal_evidence", constraints: [
                        .typedField(key: "target_ref", type: .string),
                        .valueEquals(key: "before.read_source", expected: .string("ax_track_name")),
                        .valueEquals(key: "before.provenance", expected: .string("live_independent")),
                        .valueEquals(key: "before.field", expected: .string("name")),
                        .typedField(key: "before.observed", type: .string),
                        .valueEquals(key: "read.read_source", expected: .string("ax_track_name")),
                        .valueEquals(key: "read.provenance", expected: .string("live_independent")),
                        .valueEquals(key: "read.field", expected: .string("name")),
                        .typedField(key: "read.observed", type: .string),
                        .utf8StringsEqual(keyA: "before.observed", keyB: "read.observed"),
                    ]),
                ],
            ]),
            .typedField(key: "state_history", type: .array),
        ]
    )

    // SystemDispatcher `saga_cancel` reaches encodeStateA ONLY on the
    // `.cancelled(outcome, verified)` journal result WITH `verified == true` (an
    // unverified cancellation is State B sagaReconciliationRequired; pending is
    // State B sagaCancellationPending), so the State-A envelope proves the
    // compensation was CONFIRMED. `status:"cancelled"` is the terminal state,
    // `journal_scope`/`journal_survives_process_restart` are the session-journal
    // markers, and `outcome` carries the compensated result body.
    static let systemSagaCancel = SafeMutationOracle.oracle(
        .systemSagaCancel,
        semantics: [
            .valueEquals(key: "journal_scope", expected: .string("session")),
            .valueEquals(key: "journal_survives_process_restart", expected: .bool(false)),
            .valueEquals(key: "status", expected: .string("cancelled")),
            .typedField(key: "idempotency_key", type: .string),
            .typedField(key: "outcome", type: .object),
        ]
    )

    // SystemDispatcher `setup_arm_key` reaches encodeStateA on TWO outcomes —
    // `.alreadyConfigured` (verify-first fast path: the mapping already worked) and
    // `.configuredAndVerified` (GUI assignment confirmed by a live record-arm flip).
    // Both are gated on a FUNCTIONAL arm-flip verification (#413), which is what the
    // State-A envelope structurally proves. Their `evidence.extras` differ (the GUI
    // path emits the window/search/chord fields), so the only pinnable shared
    // content is the dispatcher-added constant `command:"Toggle Track Record Enable"`
    // (the exact Key Command the setup assigns) plus `chord` (the resolved chord
    // label) and `write_source` (always emitted by Evidence.extras). `write_source`
    // is shape-only (its value differs between the two State-A branches), so it is
    // typed, not value-pinned.
    static let systemSetupArmKey = SafeMutationOracle.oracle(
        .systemSetupArmKey,
        semantics: [
            .valueEquals(key: "command", expected: .string(AXLocalePolicy.recordArmKeyCommandName.canonical)),
            .typedField(key: "chord", type: .string),
            .typedField(key: "write_source", type: .string),
        ]
    )

    // SystemDispatcher `export_support_bundle` → encodeStateA({bundle_path, files})
    // ONLY after the bundle is written AND the created directory re-passes the
    // containment re-check (`createdBundleDirectoryIsContained`) — an escaped or
    // failed write is State C supportBundleExportFailed. The envelope carries the
    // value constraints (satisfying the anti-checkbox gate); the semantic content is
    // all environment-dependent (an absolute path and per-file sha256s, no
    // constant), so the honest pin is STRUCTURAL: a NON-EMPTY `files` manifest whose
    // entries carry `name`+`sha256`, plus a `bundle_path`. `.nonEmptyArray(files)`
    // is the "something was actually bundled" invariant — an empty manifest is not a
    // successful export.
    static let systemExportSupportBundle = SafeMutationOracle.oracle(
        .systemExportSupportBundle,
        semantics: [
            .nonEmptyArray(key: "files"),
            .typedField(key: "bundle_path", type: .string),
            .typedField(key: "files.0.name", type: .string),
            .typedField(key: "files.0.sha256", type: .string),
        ]
    )

    // MARK: - #373 Phase B3 — midi safe-mutation oracles

    // File-artifact facts only; these do not pin project/import equivalence.
    static let midiExportTrackMIDI = nativeTrackMIDIOracle(.midiExportTrackMIDI)
    static let midiReadTrackNotes = nativeTrackMIDIOracle(.midiReadTrackNotes)
    static let midiTransformRegion = SafeMutationOracle.oracle(.midiTransformRegion, semantics: [
        .valueEquals(key: "phase", expected: .string("applied")),
        .valueEquals(key: "write_attempted", expected: .bool(true)),
        .numericRange(key: "selected_count", min: 1, max: 1),
        .numericRange(key: "after.velocity", min: 1, max: 127),
        .typedField(key: "region_ref", type: .string),
        .typedField(key: "plan_ref", type: .string),
        .typedField(key: "after_digest", type: .string),
    ])

    private static func nativeTrackMIDIOracle(_ id: OperationID) -> OperationOracle {
        SafeMutationOracle.oracle(id, semantics: [
            .valueEquals(key: "provider", expected: .string("native_whole_project_smf_export")),
            .valueEquals(key: "verification_scope", expected: .string("export_artifact_and_track_binding")),
            .valueEquals(key: "timing_origin", expected: .string("smf_tick_zero")),
            .valueEquals(key: "project_timeline_mapping", expected: .string("unproven")),
            .valueEquals(key: "import_comparison", expected: .string("not_performed")),
            .valueEquals(key: "smf_format", expected: .number(1)),
            .numericRange(key: "ppq", min: 1, max: 32_767),
            .numericRange(key: "smf_track_count", min: 2, max: 65_535),
            .typedField(key: "project_ref", type: .string),
            .typedField(key: "target_ref", type: .string),
            .typedField(key: "notes", type: .array),
        ] + (id == .midiExportTrackMIDI ? [.typedField(key: "path", type: .string)] : []))
    }

    // AccessibilityChannel+MIDIImport `defaultImportMIDIFile` → encodeStateA (chain
    // [.accessibility]). State A is reached ONLY when a new track appeared
    // (`afterCount > beforeCount` → `observed_delta` ≥ 1), no imported lane is a GM
    // Device / external-MIDI synth lane (else honest State B importedAsGMDevice),
    // and at least one imported MIDI region was read back (`importedRegions`
    // non-empty). So `.numericRange(imported_region_count, min: 1)` +
    // `.nonEmptyArray(imported_regions)` are the genuine "the imported content is
    // present" invariants, and `.numericRange(observed_delta, min: 1)` is the
    // "a track was created" invariant. `via:"ax_menu_import"` is the fixed
    // provenance and `file_open_dialog_seen:true` is hardcoded on the State-A path
    // (the import sheet was observed).
    static let midiImportFile = SafeMutationOracle.oracle(
        .midiImportFile,
        semantics: [
            .valueEquals(key: "via", expected: .string("ax_menu_import")),
            .valueEquals(key: "file_open_dialog_seen", expected: .bool(true)),
            .numericRange(key: "observed_delta", min: 1, max: 10_000),
            .numericRange(key: "imported_region_count", min: 1, max: 100_000),
            .nonEmptyArray(key: "imported_regions"),
            .typedField(key: "requested", type: .string),
            .typedField(key: "track_count_before", type: .number),
            .typedField(key: "track_count_after", type: .number),
        ]
    )

    // MIDIDispatcher `mmc_locate` is DUAL-path: a `bar` param routes
    // `transport.goto_position` and runs the SAME `finalizeGotoPositionResult` as
    // transport.goto_position/navigate.goto_bar, so its verified State A is that
    // identical shape — `requested == observed` playhead position (an independent
    // transport-state read, so a genuine request↔readback pin) plus
    // `verification_source:"transport_state"`. The `time` (SMPTE) sub-path routes
    // mmc.locate to [.coreMIDI] and is honest send-only State B, which the envelope
    // correctly rejects (it is not a verified write). This oracle pins the verified
    // bar-path State A; it is NOT a send-only op, so — unlike mmc_play/stop/record —
    // it is covered rather than excluded.
    static let midiMMCLocate = SafeMutationOracle.oracle(
        .midiMMCLocate,
        semantics: [
            .valueEquals(key: "verification_source", expected: .string("transport_state")),
            .fieldsEqual(keyA: "requested", keyB: "observed"),
            .optionalTypedField(key: "observed_time_position", type: .string),
        ]
    )

    // MARK: - #373 Phase B4 — plugin-insert / edit safe-mutation oracles

    // Each composes `SafeMutationOracle.verifiedEnvelope` (State A + verified +
    // success) with the op's own invariant, derived by READING its dispatcher/
    // channel handler. The envelope is always FIRST, so no oracle asserts what
    // changed before proving it was verified. (The export executors are the
    // exception — they emit a run RECORD, not an HC State-A envelope — see
    // projectExportRun.)
    //
    // mixer

    // AccessibilityChannel+Plugins `defaultInsertPlugin` → encodeStateA (chain
    // [.accessibility] for plugin.insert; MixerDispatcher.insert_plugin routes it
    // after a confirmation gate). State A is reached ONLY when the polled slot name
    // is non-nil AND `spec.matches(observed)` (the read-back plugin name normalizes
    // to the requested canonical name), so the "the plugin landed" proof is
    // STRUCTURAL — the envelope carries it. The pinnable content is the hardcoded
    // `verify_source:"ax_plugin_slot"` (the readback provenance), the requested
    // `plugin_name` domain (the allowlisted stock inserts — a claim of any other
    // plugin is caught), and the shape of the readback (`observed_plugin_name` is a
    // string on every State A, `track`/`slot` the addressed target). NOT
    // `.fieldsEqual(plugin_name, observed_plugin_name)`: `spec.matches` is a
    // case/whitespace-normalized compare, so a legitimate State A may carry a
    // differently-cased `observed_plugin_name` that an exact equality would
    // false-reject — the match itself is the structural State-A gate.
    static let mixerInsertPlugin = SafeMutationOracle.oracle(
        .mixerInsertPlugin,
        semantics: [
            .valueEquals(key: "verify_source", expected: .string("ax_plugin_slot")),
            .enumMember(key: "plugin_name", allowed: PluginInsertMenuCanon.measuredPluginNames.sorted()),
            .typedField(key: "observed_plugin_name", type: .string),
            .typedField(key: "track", type: .number),
            .typedField(key: "slot", type: .number),
        ]
    )

    // plugins

    // AccessibilityChannel+VerifiedPlugins `defaultInsertVerified` →
    // encodeV2StateA (HC v2, chain [.accessibility]). The verified-insert path:
    // State A is reachable ONLY through the post-insert `get_inventory` readback
    // diff, and the handler gates it on `observedID == pluginID` (the requested
    // canonical id) AND `observedSlot == insert` (the requested slot) — every other
    // outcome (mismatch, landed-at-different-slot, readback-unavailable) fails closed
    // to State C/B. The envelope's `target_identity` carries the REQUESTED
    // {track_index, insert, plugin_id}, while `observed_plugin_id`/`observed_slot`
    // are the INDEPENDENT post-insert readback — so
    // `.fieldsEqual(target_identity.plugin_id, observed_plugin_id)` and
    // `.fieldsEqual(target_identity.insert, observed_slot)` are GENUINE
    // request↔readback pins (the RIGHT plugin landed in the RIGHT slot), not
    // same-source echoes. Plus `hc_schema:2`, the `operation` identity, and the
    // hardcoded `verify_source:"ax_plugin_inventory"` (the sole State-A provenance).
    // `write_source` is driver-supplied (trace-derived, defaulting to
    // ax_exact_slot_popup), so it is shape-typed, not value-pinned.
    static let pluginsInsertVerified = SafeMutationOracle.oracle(
        .pluginsInsertVerified,
        semantics: [
            .valueEquals(key: "hc_schema", expected: .number(2)),
            .valueEquals(key: "operation", expected: .string("logic_plugins.insert_verified")),
            .valueEquals(key: "verify_source", expected: .string("ax_plugin_inventory")),
            .fieldsEqual(keyA: "target_identity.plugin_id", keyB: "observed_plugin_id"),
            .fieldsEqual(keyA: "target_identity.insert", keyB: "observed_slot"),
            .typedField(key: "write_source", type: .string),
        ]
    )

    // project

    // ProjectExportExecutor.aggregate → `logic_pro_mcp_export_run.v1` RunResult
    // (ProjectDispatcher `export_run`). NOTE — this op is DELIBERATELY NOT built
    // through `SafeMutationOracle.oracle`: the executor emits a run RECORD keyed on
    // `status`, not an `HonestContract.encodeStateA` envelope (there is no
    // state/verified field). Pinning `state:"A"` would encode a shape the handler
    // never emits. The run record does carry explicit success/terminal/no-human
    // fields so a consumer does not need to infer them from status. The
    // verified-execution proof is `status:"completed"`,
    // which the aggregator emits ONLY when `artifacts_failed == 0 &&
    // artifacts_uncertain == 0` — so `.valueEquals(artifacts_uncertain, 0)` +
    // `.valueEquals(artifacts_failed, 0)` are pinned ALONGSIDE the status as
    // independent guards (a handler that mislabels a partial run "completed" is
    // caught, mirroring the State-A triple-guard). `confirmed:true` (a completed run
    // is always a confirmed execution), the `run` mode (per-op discriminator — the
    // executor emits `mode: resume ? "resume" : "run"`), and the schema tag are the
    // hardcoded provenance. `artifacts_total >= 1` + a non-empty `projects` array are
    // the anti-vacuity gate (a "completed" export that produced nothing is not a
    // verified execution). Per-artifact HC state is not pinned at
    // `projects.0.artifacts.0` because the first project need not carry the first
    // artifact — the aggregate `artifacts_failed/uncertain == 0` captures the
    // per-artifact "every artifact reached State A" invariant.
    // ProjectBounce.run → HonestContract State A, emitted only when the PCM header read from the
    // written file matches the request (otherwise State B readback_mismatch).
    static let projectBounce = OperationOracle(
        .projectBounce,
        strength: .shapeAndDomain,
        constraints: [
            .valueEquals(key: "state", expected: .string("A")),
            .valueEquals(key: "verified", expected: .bool(true)),
            .valueEquals(key: "success", expected: .bool(true)),
            .valueEquals(key: "source", expected: .string("file_header")),
            .valueEquals(key: "matches_request", expected: .bool(true)),
            .enumMember(key: "file_type", allowed: ["wav", "aiff", "caf"]),
            .enumMember(key: "bit_depth", allowed: ["16", "24", "32f"]),
            .numericRange(key: "size_bytes", min: 1, max: 1e12),
            .numericRange(key: "channel_count", min: 1, max: 64),
            .typedField(key: "path", type: .string),
        ]
    )

    static let projectExportRun = OperationOracle(
        .projectExportRun,
        strength: .shapeAndDomain,
        constraints: [
            .valueEquals(key: "schema", expected: .string("logic_pro_mcp_export_run.v1")),
            .valueEquals(key: "mode", expected: .string("run")),
            .valueEquals(key: "confirmed", expected: .bool(true)),
            .valueEquals(key: "status", expected: .string("completed")),
            .valueEquals(key: "success", expected: .bool(true)),
            .valueEquals(key: "terminal", expected: .bool(false)),
            .valueEquals(key: "safe_to_retry", expected: .bool(false)),
            .valueEquals(key: "human_intervention_required", expected: .bool(false)),
            .valueEquals(key: "human_intervention_requests", expected: .number(0)),
            .valueEquals(key: "human_dependent_transitions", expected: .number(0)),
            .valueEquals(key: "artifacts_uncertain", expected: .number(0)),
            .valueEquals(key: "artifacts_failed", expected: .number(0)),
            .numericRange(key: "artifacts_total", min: 1, max: 100_000),
            .nonEmptyArray(key: "projects"),
            .typedField(key: "projects.0.artifacts", type: .array),
        ]
    )

    // ProjectExportExecutor.aggregate → same `logic_pro_mcp_export_run.v1` RunResult
    // as export_run, reached through ProjectDispatcher `export_resume` (idempotent
    // resume). The ONLY wire difference is `mode:"resume"` (the per-op discriminator),
    // so this oracle is export_run's twin with the mode flipped. A completed resume
    // may legitimately be all-SKIPPED (`artifacts_verified:0`, `artifacts_skipped:N`
    // — already-present-and-verified artifacts), so `artifacts_verified` is NOT
    // pinned to a minimum; the "nothing went wrong" gate (uncertain/failed == 0) plus
    // the non-vacuity gate (artifacts_total >= 1) are the shared verified-run pins.
    static let projectExportResume = OperationOracle(
        .projectExportResume,
        strength: .shapeAndDomain,
        constraints: [
            .valueEquals(key: "schema", expected: .string("logic_pro_mcp_export_run.v1")),
            .valueEquals(key: "mode", expected: .string("resume")),
            .valueEquals(key: "confirmed", expected: .bool(true)),
            .valueEquals(key: "status", expected: .string("completed")),
            .valueEquals(key: "success", expected: .bool(true)),
            .valueEquals(key: "terminal", expected: .bool(false)),
            .valueEquals(key: "safe_to_retry", expected: .bool(false)),
            .valueEquals(key: "human_intervention_required", expected: .bool(false)),
            .valueEquals(key: "human_intervention_requests", expected: .number(0)),
            .valueEquals(key: "human_dependent_transitions", expected: .number(0)),
            .valueEquals(key: "artifacts_uncertain", expected: .number(0)),
            .valueEquals(key: "artifacts_failed", expected: .number(0)),
            .numericRange(key: "artifacts_total", min: 1, max: 100_000),
            .nonEmptyArray(key: "projects"),
            .typedField(key: "projects.0.artifacts", type: .array),
        ]
    )

    // ProjectDispatcher `handleCleanupApply` → encodeStateA. cleanup_apply executes
    // ONE cleanup-plan rename step by delegating each target to the existing
    // TrackDispatcher.rename path, and reaches State A ONLY after EVERY target's
    // nested rename returned a verified State A (the loop fails closed to State C the
    // moment any target comes back isError/unverified) — so the "every rename
    // landed" proof is STRUCTURAL, carried by the envelope. The pinnable content is
    // the hardcoded provenance: `op:"project.cleanup_apply"` (NOTE the key is `op`,
    // not `operation`), the fixed `tool:"logic_tracks"` + `command:"rename"` (only
    // rename_* steps are executable), and `verify_source:"track.rename ax_readback"`
    // (the inherited readback provenance). `target_track_indices` + `applied` are
    // pinned NON-EMPTY (at least one track was actually renamed — an empty batch is
    // not a verified apply), and `step_id` is the applied plan step.
    static let projectCleanupApply = SafeMutationOracle.oracle(
        .projectCleanupApply,
        semantics: [
            .valueEquals(key: "op", expected: .string("project.cleanup_apply")),
            .valueEquals(key: "tool", expected: .string("logic_tracks")),
            .valueEquals(key: "command", expected: .string("rename")),
            .valueEquals(key: "verify_source", expected: .string("track.rename ax_readback")),
            .nonEmptyArray(key: "target_track_indices"),
            .nonEmptyArray(key: "applied"),
            .typedField(key: "step_id", type: .string),
        ]
    )

    // edit

    // AccessibilityChannel+Editing `defaultToggleStepInputKeyboard` → encodeStateA
    // (EditDispatcher routes edit.toggle_step_input [.accessibility, …]; the
    // midiKeyCommands/cgEvent fallbacks are send-only State B, so the AX path is the
    // ONLY State-A shape). State A is reached ONLY when the Step Input Keyboard
    // window open-state CHANGED after the menu press (`observedOpen != previousOpen`,
    // polled from the live AX window list), and the envelope carries both reads
    // (`previous_open`/`observed_open`) — so `observed_open == !previous_open`
    // (`.booleanFlipped`) is the GENUINE "the window toggled" invariant, relating two
    // independent AX reads, not a same-source echo. Plus the hardcoded
    // `operation:"edit.toggle_step_input"` and `via:"window-menu"` provenance.
    static let editToggleStepInput = SafeMutationOracle.oracle(
        .editToggleStepInput,
        semantics: [
            .valueEquals(key: "operation", expected: .string("edit.toggle_step_input")),
            .valueEquals(key: "via", expected: .string("window-menu")),
            .booleanFlipped(keyA: "observed_open", keyB: "previous_open"),
        ]
    )

    // AccessibilityChannel+Regions `defaultMoveSelectedRegionToPlayhead` → encodeStateA
    // (EditDispatcher routes the command to `region.move_to_playhead`, whose only channel is
    // .accessibility). Derived by reading the handler, and every predicate below relates two
    // INDEPENDENT reads rather than echoing an input back:
    //
    //   region_name / post_track_index   the selected region read BEFORE the menu click and the one
    //                                    read AFTER it. State A is reached only when they are the
    //                                    same region, which is what stops a selection that drifted
    //                                    mid-click from certifying a region the caller never asked
    //                                    about (#575). `startBar` cannot serve as that identity —
    //                                    it is the property the operation changes.
    //   observed / post_start_bar        `observed` IS the post-click start bar; pinned so a future
    //                                    edit cannot quietly report the requested value there.
    //   requested / playhead_bar         `requested` IS the playhead read from the transport, not a
    //                                    caller-supplied number — this operation takes no params.
    //   post_start_bar ~ playhead_bar    the landing rule, with the ±1 the handler allows for snap
    //                                    rounding. NOT `.fieldsEqual`: State A does not promise an
    //                                    exact match, and pinning one would describe a contract the
    //                                    handler never made.
    // Receipt oracle for the explicit AX-only Mixer mode, not a separate getter or
    // qualification of legacy blind toggles, other views, or a native session.
    static let navigateSetMixerVisibility = SafeMutationOracle.oracle(
        .navigateToggleView,
        semantics: [
            .enumMember(key: "operation", allowed: ["view.set_mixer_visibility"]),
            .typedField(key: "requested_visible", type: .bool),
            .typedField(key: "before_visible", type: .bool),
            .typedField(key: "after_visible", type: .bool),
            .typedField(key: "write_attempted", type: .bool),
            .fieldsEqual(keyA: "requested_visible", keyB: "after_visible"),
            .valueEquals(key: "menu_restored", expected: .bool(true)),
            .enumMember(key: "visibility_source", allowed: ["ax_bound_mixer"]),
        ]
    )

    static let editMoveToPlayhead = SafeMutationOracle.oracle(
        .editMoveToPlayhead,
        semantics: [
            .fieldsEqual(keyA: "region_name", keyB: "post_region_name"),
            .fieldsEqual(keyA: "pre_track_index", keyB: "post_track_index"),
            .fieldsEqual(keyA: "observed", keyB: "post_start_bar"),
            .fieldsEqual(keyA: "requested", keyB: "playhead_bar"),
            .numericNear(keyA: "post_start_bar", keyB: "playhead_bar", within: .absolute(1)),
            .typedField(key: "via", type: .string),
        ]
    )

    // MCUChannel.executeBank. #862's ten 2026-09-27 locale records establish the
    // upper-row witness. `requested_step_windows` now separates exactly one row
    // per caller-requested bank step from the legacy `step_windows` diagnostic,
    // which may additionally contain ambiguity-probe rows. State A therefore
    // requires every requested step to have moved, the ordered requested-row
    // count to match, and every successive row to differ from the row before it.
    // One requested right step can use two probe presses, hence at most 3 * 31
    // presses. Bookkeeping stays shape-only because it is local state, not Logic
    // readback.
    static let mixerBank = SafeMutationOracle.oracle(
        .mixerBank,
        semantics: [
            .valueEquals(key: "operation", expected: .string("mixer.bank")),
            .valueEquals(key: "channel", expected: .string("MCU")),
            .enumMember(key: "direction", allowed: ["left", "right"]),
            .numericRange(key: "banks_requested", min: 1, max: 31),
            .fieldsEqual(keyA: "banks_requested", keyB: "banks_moved"),
            .numericRange(key: "bank_presses_sent", min: 1, max: 93),
            .numericMinimum(key: "upper_row_writes_observed", min: 1),
            .typedField(key: "bank_bookkeeping_before", type: .number),
            .typedField(key: "bank_bookkeeping_after", type: .number),
            .typedField(key: "window_before", type: .string),
            .typedField(key: "window_after", type: .string),
            .nonEmptyArray(key: "step_windows"),
            .arrayCountEquals(key: "requested_step_windows", countKey: "banks_requested", offset: 0),
            .orderedStringArrayChanges(key: "requested_step_windows", initialKey: "window_before"),
            .valueEquals(key: "bank_probe_unresolved", expected: .bool(false)),
            .bankRequestedWindowWitness(
                traceKey: "step_windows",
                requestedKey: "requested_step_windows",
                directionKey: "direction",
                disambiguatedCountKey: "bank_steps_disambiguated",
                pressesKey: "bank_presses_sent",
                writesKey: "upper_row_writes_observed",
                finalKey: "window_after"
            ),
            .nonEmptyArray(key: "strips"),
            .valueEquals(key: "verify_source", expected: .string("mcu_lcd_upper_row")),
        ]
    )

    // AccessibilityChannel+OutputAssignment `setOutputVerified`. The product
    // contract grants State A only after the same strip's output reader echoes
    // the requested destination while the Mixer population stays fixed. The
    // handler also has a verified no-write branch when that destination was
    // already present. The alternatives keep those shapes distinct: a changing
    // write must prove a real before/after difference plus closed-menu and
    // unchanged-population custody, while a no-write receipt must prove the
    // before/after/destination identity. Native acceptance remains a separate
    // #291 evidence decision; this oracle validates only the response envelope.
    static let mixerSetOutputVerified = SafeMutationOracle.oracle(
        .mixerSetOutputVerified,
        semantics: [
            .valueEquals(key: "operation", expected: .string("mixer.set_output_verified")),
            .valueEquals(key: "verify_source", expected: .string("ax_output_slot")),
            .outputAssignment(key: "before"),
            .outputAssignment(key: "destination"),
            .outputAssignment(key: "after"),
            .fieldsEqual(keyA: "after", keyB: "destination"),
            .anyOf([
                [.integerMinimum(key: "mixer_strip_index", min: 0)],
                [.integerMinimum(key: "track", min: 0)],
            ]),
            .anyOf([
                [
                    .valueEquals(key: "changed", expected: .bool(false)),
                    .valueEquals(key: "write_attempted", expected: .bool(false)),
                    .fieldsEqual(keyA: "before", keyB: "after"),
                    .enumMember(key: "after.kind", allowed: ["bus", "physical", "stereo_output"]),
                    .integerMinimum(key: "strip_count_before", min: 0),
                ],
                [
                    .valueEquals(key: "changed", expected: .bool(true)),
                    .valueEquals(key: "write_attempted", expected: .bool(true)),
                    .fieldsDiffer(keyA: "before", keyB: "after"),
                    .anyOf([
                        [
                            .enumMember(key: "before.kind", allowed: ["bus", "physical", "stereo_output"]),
                            .enumMember(key: "after.kind", allowed: ["bus", "physical", "stereo_output"]),
                        ],
                        [
                            .valueEquals(key: "before.kind", expected: .string("no_output")),
                            .valueEquals(key: "after.kind", expected: .string("stereo_output")),
                        ],
                        [
                            .valueEquals(key: "before.kind", expected: .string("stereo_output")),
                            .valueEquals(key: "after.kind", expected: .string("no_output")),
                        ],
                    ]),
                    .integerMinimum(key: "strip_count_before", min: 0),
                    .integerMinimum(key: "strip_count_after", min: 0),
                    .fieldsEqual(keyA: "strip_count_before", keyB: "strip_count_after"),
                    .valueEquals(key: "popup_menu_state", expected: .string("closed")),
                    .nonEmptyArray(key: "menu_path"),
                ],
            ]),
        ]
    )
}
