import ApplicationServices
import Foundation

/// #346 — live AX reader + executor for the pure `ModalReconciliation` core.
/// Reads the MAIN WINDOW's sheet (native AX; `dialogPresent` scans only
/// top-level windows and MISSES a main-window sheet) into `ModalSignals`,
/// classifies + decides via the pure core, and performs the sanctioned recovery
/// (click "Create" / confirm delete / cancel a stray menu). Unknown sheets fail
/// closed — never blindly dismissed.
extension AccessibilityChannel {

    /// #453: why an authorized alert acknowledgement was refused at click time.
    ///
    /// A refusal is a SAFETY OUTCOME, not an error to be swallowed — the operator
    /// needs to know the server declined to click and why. Every case is a
    /// structural fact about the AX tree; none of them carries dialog text,
    /// button titles or any other UI content, because a refusal reason travels
    /// into extras and logs where user content must never appear.
    enum AlertAcknowledgeRefusal: String, Sendable {
        /// The classifier's dialog element was not carried to the executor.
        case targetUnavailable = "alert_target_unavailable"
        /// No blocking dialog is present any more — it closed itself.
        case targetGone = "alert_target_gone"
        /// A blocking dialog is present, but not the one that was classified.
        case targetChanged = "alert_target_changed"
        /// The re-read button count is not exactly one, so this is a CHOICE.
        case buttonCountChanged = "alert_button_count_changed"
        /// The single button was found but the press itself failed.
        case pressFailed = "alert_press_failed"
    }

    /// A fixed, content-free reason why the complete modal observation could
    /// not establish its blocker set. These values name an observation failure;
    /// none authorizes an action or relaxes the clean-State-A gate.
    enum ModalReadFailure: Sendable, Equatable {
        case appRootUnavailable
        case mainWindowReadFailed(AXHelpers.AXStatusError)
        case axWindowsPayloadUninterpretable
        case axWindowsReadFailed(AXHelpers.AXStatusError)
        case windowSheetReadFailed(AXHelpers.AXStatusError)
        case descendantTraversalDepthCap
        case topLevelWindowModalReadFailed(AXHelpers.AXStatusError)
        case strayMenuReadFailed
        /// The operation's deadline passed during the sheet walk; the walk stopped unfinished.
        case deadlineReached

        var wireReason: String {
            switch self {
            case .appRootUnavailable: return "app_root_unavailable"
            case .mainWindowReadFailed: return "main_window_read_failed"
            case .axWindowsPayloadUninterpretable: return "axwindows_payload_uninterpretable"
            case .axWindowsReadFailed: return "axwindows_read_failed"
            case .windowSheetReadFailed: return "window_sheet_read_failed"
            case .descendantTraversalDepthCap: return "descendant_traversal_depth_cap"
            case .topLevelWindowModalReadFailed: return "top_level_window_modal_read_failed"
            case .strayMenuReadFailed: return "stray_menu_read_failed"
            case .deadlineReached: return "deadline_reached"
            }
        }

        private var status: AXHelpers.AXStatusError? {
            switch self {
            case .mainWindowReadFailed(let error),
                 .axWindowsReadFailed(let error),
                 .windowSheetReadFailed(let error),
                 .topLevelWindowModalReadFailed(let error):
                return error
            case .appRootUnavailable,
                 .axWindowsPayloadUninterpretable,
                 .descendantTraversalDepthCap,
                 .strayMenuReadFailed,
                 .deadlineReached:
                return nil
            }
        }

        /// Whether this failure came from the sheet scan and therefore SHOULD be accompanied by a
        /// `ModalSheetScanFailureDetail` naming the node it gave up on. The other cases arise before or
        /// beside that scan and have no node to name, so their missing detail is correct rather than a
        /// gap. `mergeReconcileExtras` uses this to tell those two situations apart instead of letting
        /// both look identical in the receipt.
        var originatesInSheetScan: Bool {
            switch self {
            case .windowSheetReadFailed, .descendantTraversalDepthCap, .deadlineReached:
                return true
            case .mainWindowReadFailed, .axWindowsReadFailed, .topLevelWindowModalReadFailed,
                 .appRootUnavailable, .axWindowsPayloadUninterpretable, .strayMenuReadFailed:
                return false
            }
        }

        /// #554: write this failure's fields TOTALLY — set the status pair, or remove it.
        ///
        /// `verifyTrackCreation` merges twice into one dictionary, and the status keys were written only
        /// when the reason carried a status. A reason that carries none — `stray_menu_read_failed`,
        /// `descendant_traversal_depth_cap` — therefore left the PREVIOUS reason's status standing beside
        /// it, so a receipt could read `stray_menu_read_failed` with a `-25200` that belonged to a sheet
        /// scan in an earlier poll. These two fields annotate whichever reason is currently reported;
        /// they have to move with it or they describe something else.
        func apply(to extras: inout [String: Any]) {
            extras["reconciled_modal_unreadable_reason"] = wireReason
            // Gate on the STATUS, not on its symbolic name. `AXStatusError.malformedAttribute` is a
            // production sentinel (`Int32.min + 1`) that is deliberately outside `AXError`, so it has no
            // symbolic name — and keying on the name deleted both fields for a failure that HAD a status,
            // turning "we did not read one" into an assertion that none existed. That sentinel exists
            // precisely to publish "a malformed payload has not said false"; dropping it at the exposure
            // boundary destroys the distinction it was added for. `diagnosticLabel` names both kinds.
            if let status {
                extras["reconciled_modal_unreadable_ax_status"] = Int(status.raw)
                extras["reconciled_modal_unreadable_ax_status_name"] = status.symbolicName ?? status.diagnosticLabel
            } else {
                extras.removeValue(forKey: "reconciled_modal_unreadable_ax_status")
                extras.removeValue(forKey: "reconciled_modal_unreadable_ax_status_name")
            }
        }
    }

    /// #549: structural facts about the exact node where the sheet scan gave
    /// up, captured beside a `.windowSheetReadFailed` /
    /// `.descendantTraversalDepthCap` `ModalReadFailure` so a receipt can
    /// name WHICH node and WHICH scan, not only a status code. This is kept
    /// as a companion value rather than folded into `ModalReadFailure`
    /// itself so every existing `ModalReadFailure` equality check (dozens,
    /// across #538's fixtures) keeps comparing exactly the same two cases it
    /// always has — this type only ever ADDS a receipt field, it never
    /// changes what `unreadableReason` compares equal to.
    ///
    /// HARD CONSTRAINT: every field here is a structural fact (a role, an
    /// ordinal child index, which scan was running) — never a window title,
    /// `AXDescription`, `AXValue`, or any other string a user authored. A
    /// value built from this type must remain safe to paste into a bug
    /// report or ship in a log.
    struct ModalSheetScanFailureDetail: Sendable, Equatable {
        /// Which of the sheet scan's three entry points was running when the
        /// read failed. The direct scan of the main window and the scan over
        /// every OTHER window each get their own label; a failure reached
        /// through either one's recursive descent (below the window's direct
        /// children) is reported as `recursiveDescendantWalk` regardless of
        /// which window started it, because at that depth the failure is
        /// genuinely inside the generic descendant walk, not the top-level
        /// per-window dispatch.
        enum Site: String, Sendable, Equatable {
            case mainWindowFirstSheetLookup = "main_window_first_sheet_lookup"
            case anyWindowSheetLookup = "any_window_sheet_lookup"
            case recursiveDescendantWalk = "recursive_descendant_walk"
        }

        /// Which read on the failing node did not answer. `depthCapped` is
        /// not an AX attribute read at all — the traversal gave up before
        /// attempting one — but it names the same "which scan step gave up"
        /// question the other two answer.
        enum Attribute: String, Sendable, Equatable {
            case children = "AXChildren"
            case role = "AXRole"
            case depthCapped = "depth_cap"
        }

        /// One step of the root-to-node ordinal path: the index of the taken
        /// child within its parent's `AXChildren`, and the parent's own role
        /// (`nil` only for the window root itself, whose role this scan
        /// never independently reads).
        struct PathStep: Sendable, Equatable {
            let parentRole: String?
            let childIndex: Int
        }

        let site: Site
        let attribute: Attribute
        /// The failing node's own role, when it was already known before the read that failed.
        ///
        /// `nil` in two distinct situations, and the receipt cannot tell them apart — say so rather than
        /// implying otherwise. Either the failing read WAS the role lookup, or the failing node is the
        /// window root, whose role this scan never reads (`firstSheetLookup` enters the walk with no
        /// role for it). So an `AXChildren` failure does NOT always carry a role: a failed `AXChildren`
        /// read on the window itself — an ordinary occurrence while Logic rebuilds — reports `nil` here
        /// with an empty path.
        let subjectRole: String?
        /// Root-to-node ordinal path, one entry per level of descent from
        /// the window root down to (but not including) the failing node.
        let path: [PathStep]
        // There is deliberately NO "would the scan have answered absent" field. One was specified and
        // built, and it was wrong: for an `AXChildren` or depth-cap failure it reported `true` — the
        // failing node is provably not the sheet — while the subtree BELOW that node went entirely
        // unexamined and may hold it. In the likeliest real case, Logic wedged on a sheet this scan
        // cannot read, that field would have told an investigator the failed read could not have hidden
        // it. A confidently wrong pointer is worse than none, and this type exists precisely because
        // confident wrongness cost three misdiagnoses.
        //
        // What is known is already carried, without a counterfactual:
        //   `subjectRole` present — the node's role was read and is not a sheet
        //   `subjectRole` nil     — the node was never identified; it could have been the sheet
        //   either way            — everything below the failing node is unexamined, which is exactly
        //                           why the verdict was `.unreadable` rather than `.absent`

        /// Emitted when the sheet scan reported a failure but no detail reached the receipt. It marks a
        /// hole in this feature's own coverage rather than a fact about Logic, and it is deliberately
        /// shaped like the real value so a reader scanning for the field finds something instead of
        /// nothing.
        /// Computed rather than a stored `static let`: a `[String: Any]` is not `Sendable`, so storing it
        /// globally is a concurrency error under this toolchain.
        static var unrecordedEnvelopeValue: [String: Any] {
            [
                "site": "unrecorded",
                "note": "the sheet scan reported a failure but no node detail reached this receipt; "
                    + "a set-site for the failure reason is missing its companion detail"
            ]
        }

        var envelopeValue: [String: Any] {
            var value: [String: Any] = [
                "site": site.rawValue,
                "attribute": attribute.rawValue,
                "path": path.map { step -> [String: Any] in
                    var entry: [String: Any] = ["child_index": step.childIndex]
                    if let parentRole = step.parentRole {
                        entry["parent_role"] = parentRole
                    }
                    return entry
                },
            ]
            if let subjectRole {
                value["subject_role"] = subjectRole
            }
            return value
        }
    }

    /// Outcome of one reconciliation pass, surfaced as honest extras by callers.
    struct ModalReconcileOutcome: Sendable, Equatable {
        let kind: ModalReconciliation.BlockingModalKind
        let decision: ModalReconciliation.ModalReconcileDecision
        let performed: Bool
        /// True only when this pass actually issued the classifier-bound action.
        /// A decision describes what would be safe; it is not evidence that a
        /// press or key event was attempted.
        let actionAttempted: Bool
        /// Per-poll post-action sheet observations. These stay in-process for
        /// debug logging and tests; response envelopes carry only
        /// `witnessSummary`, never this trace.
        let sheetWitness: [ModalSheetWitnessPoll]
        /// Compact, response-safe observation summary for the action's witness.
        /// For sheet actions, `gone` says only that the captured sheet identity
        /// disappeared; it is intentionally not attributed to the direct press.
        let witnessSummary: ModalReconcileWitnessSummary?
        /// Set only when an authorized action was declined at execution time.
        /// `performed == false` alone cannot distinguish "the decision was not to
        /// act" from "the decision was to act and the executor refused", and
        /// those are very different things to report.
        let refusal: AlertAcknowledgeRefusal?
        /// Preserves a raw AX action status (for example, a stale captured
        /// element) when the runtime could provide one. This says only that AX
        /// rejected the press; it never attributes a later close to that press.
        let actionFailure: AXHelpers.AXActionError?
        /// Present only when the read was fail-closed because a required modal
        /// source could not establish its answer. This is diagnostic provenance,
        /// not a separate classifier state.
        let unreadableReason: ModalReadFailure?
        /// #549: present only alongside a `.windowSheetReadFailed` /
        /// `.descendantTraversalDepthCap` `unreadableReason` that originated
        /// from the sheet scan itself — names the exact node and scan that
        /// gave up. `nil` for every other `unreadableReason` case (an
        /// unreadable `AXWindows`/`AXMenuBar`/app-root read has no sheet-tree
        /// node to name).
        let sheetScanFailureDetail: ModalSheetScanFailureDetail?

        /// `kind == .none` names the positive modal facts that were found; it
        /// does not by itself certify that every source was readable. A
        /// no-modal result carrying this false is retryable, not an unknown
        /// sheet and not a clean State-A witness.
        var modalObservationIsComplete: Bool {
            unreadableReason == nil
        }

        /// `actionAttempted` is true whenever a press/key event was ISSUED,
        /// including when AX rejected it (`actionFailure != nil`, e.g. -25202
        /// on a stale captured button). A caller reporting that the New Track
        /// dialog's Create control was "auto-confirmed" needs the AX call to
        /// have actually been accepted, not merely tried — an attempted press
        /// that AX itself refused is not a confirmation of anything.
        var actionAccepted: Bool {
            actionAttempted && actionFailure == nil
        }

        init(
            kind: ModalReconciliation.BlockingModalKind,
            decision: ModalReconciliation.ModalReconcileDecision,
            performed: Bool,
            actionAttempted: Bool = false,
            sheetWitness: [ModalSheetWitnessPoll] = [],
            witnessSummary: ModalReconcileWitnessSummary? = nil,
            refusal: AlertAcknowledgeRefusal? = nil,
            actionFailure: AXHelpers.AXActionError? = nil,
            unreadableReason: ModalReadFailure? = nil,
            sheetScanFailureDetail: ModalSheetScanFailureDetail? = nil
        ) {
            self.kind = kind
            self.decision = decision
            self.performed = performed
            self.actionAttempted = actionAttempted
            self.sheetWitness = sheetWitness
            self.witnessSummary = witnessSummary
            self.refusal = refusal
            self.actionFailure = actionFailure
            self.unreadableReason = unreadableReason
            self.sheetScanFailureDetail = sheetScanFailureDetail
        }

        static let none = ModalReconcileOutcome(kind: .none, decision: .noAction, performed: false)
    }

    /// The one thing a post-sheet-action poll is allowed to claim. An AX failure
    /// is deliberately separate from `.gone`: it means the observation failed,
    /// not that Logic closed the sheet.
    enum ModalSheetWitnessObservation: Sendable, Equatable {
        case present
        case gone
        case unreadable(ModalSheetWitnessReadFailure)

        var diagnosticLabel: String {
            switch self {
            case .present:
                return "present"
            case .gone:
                return "gone"
            case .unreadable(let failure):
                return "unreadable_\(failure.diagnosticLabel)"
            }
        }
    }

    /// The AX read that made a sheet witness unreadable. These fixed structural
    /// tokens intentionally carry no window title, sheet text, or button label.
    enum ModalSheetWitnessReadFailure: Sendable, Equatable {
        case sheet(AXHelpers.AXStatusError)

        var diagnosticLabel: String {
            switch self {
            case .sheet(let error):
                return "sheet_\(error.diagnosticLabel)"
            }
        }
    }

    /// One ordered status-preserving observation after a sheet action.
    struct ModalSheetWitnessPoll: Sendable, Equatable {
        let index: Int
        let observation: ModalSheetWitnessObservation

        var diagnosticLabel: String {
            observation.diagnosticLabel
        }
    }

    /// The shipped form of a post-action witness. Keeping counts rather than
    /// the ordered trace prevents a normal `project.new` envelope from carrying
    /// up to 30 diagnostic entries while retaining the useful fact of what the
    /// witness observed and how often.
    struct ModalReconcileWitnessSummary: Sendable, Equatable {
        let pollCount: Int
        let observations: [String: Int]
        /// A separate, complete read of every modal source after the bound
        /// target observation. This is an observation of the blocker set, not
        /// evidence that the attempted action caused it to become clean.
        let blockerSetClear: Bool?

        init(labels: [String], blockerSetClear: Bool? = nil) {
            self.pollCount = labels.count
            self.observations = labels.reduce(into: [:]) { counts, label in
                counts[label, default: 0] += 1
            }
            self.blockerSetClear = blockerSetClear
        }

        private init(pollCount: Int, observations: [String: Int], blockerSetClear: Bool?) {
            self.pollCount = pollCount
            self.observations = observations
            self.blockerSetClear = blockerSetClear
        }

        init(sheetWitness: [ModalSheetWitnessPoll], blockerSetClear: Bool? = nil) {
            self.init(labels: sheetWitness.map(\.diagnosticLabel), blockerSetClear: blockerSetClear)
        }

        var observedGone: Bool {
            observations["gone", default: 0] > 0
        }

        var envelopeValue: [String: Any] {
            var value: [String: Any] = [
                "polls": pollCount,
                "observations": observations,
            ]
            if let blockerSetClear {
                value["blocker_set_clear"] = blockerSetClear
            }
            return value
        }

        func withBlockerSetClear(_ value: Bool) -> ModalReconcileWitnessSummary {
            ModalReconcileWitnessSummary(
                pollCount: pollCount,
                observations: observations,
                blockerSetClear: value
            )
        }
    }

    // MARK: - Public entry points

    /// Reconcile a blocking modal left by a just-completed mutation. Performs
    /// every actionable decision (clickCreate / confirmDelete / escapeMenu);
    /// fail-closed and no-action never touch the UI. `isDeleteContext` authorises
    /// confirming a delete-channel-strips sheet. A kind in `withholding` is read and reported but
    /// not acted on; see `ModalActionLatch`.
    static func reconcileAfterMutation(
        isDeleteContext: Bool,
        withholding: Set<ModalReconciliation.BlockingModalKind> = [],
        runtime: AXLogicProElements.Runtime = .production,
        witnessAttempts: Int = 30,
        witnessDelayNanoseconds: UInt64 = 100_000_000
    ) async -> ModalReconcileOutcome {
        await reconcile(
            isDeleteContext: isDeleteContext,
            preflight: false,
            clearMandatoryNewTrack: true,
            withholding: withholding,
            runtime: runtime,
            witnessAttempts: witnessAttempts,
            witnessDelayNanoseconds: witnessDelayNanoseconds
        )
    }

    /// Observe the current post-mutation blocker without issuing another action.
    /// Callers use this after one accepted-or-rejected recovery attempt to obtain
    /// a settled clean observation without repeating a possibly already-landed
    /// modal action.
    static func observeModalAfterMutation(
        isDeleteContext: Bool,
        runtime: AXLogicProElements.Runtime = .production
    ) -> ModalReconcileOutcome {
        let read = readModalSignalsAndAlertTarget(runtime: runtime)
        let kind = ModalReconciliation.classify(read.signals)
        let decision = ModalReconciliation.decide(kind: kind, isDeleteContext: isDeleteContext)
        return ModalReconcileOutcome(
            kind: kind,
            decision: decision,
            performed: false,
            unreadableReason: read.unreadableReason,
            sheetScanFailureDetail: read.sheetScanFailureDetail
        )
    }

    /// As above, but carry the arrange-window answer captured by a mutation poll
    /// into the sheet reader. The count and the clean-modal observation can then
    /// only describe one AX window, rather than independently resolving
    /// `AXMainWindow` and `AXWindows` after one another.
    static func observeModalAfterMutation(
        isDeleteContext: Bool,
        arrangeWindow: AXLogicProElements.ArrangeWindowRead,
        runtime: AXLogicProElements.Runtime = .production
    ) -> ModalReconcileOutcome {
        let read = readModalSignalsAndAlertTarget(
            runtime: runtime,
            mainWindow: modalMainWindowLookup(from: arrangeWindow)
        )
        let kind = ModalReconciliation.classify(read.signals)
        let decision = ModalReconciliation.decide(kind: kind, isDeleteContext: isDeleteContext)
        return ModalReconcileOutcome(
            kind: kind,
            decision: decision,
            performed: false,
            unreadableReason: read.unreadableReason,
            sheetScanFailureDetail: read.sheetScanFailureDetail
        )
    }

    /// Reconcile a blocking modal BEFORE starting an operation. Auto-clears a
    /// single-button informational alert and a stray open menu; the mandatory
    /// New Track sheet is auto-cleared ONLY when `clearMandatoryNewTrack` is true
    /// (the default). The CREATE path passes `false` so preflight never clicks
    /// "Create" — `createTrackViaMenu` reconciles its post-menu dialog through
    /// the bound AX Create element, and doing both would double-create. A
    /// deleteConfirm / unknownSheet is
    /// reported but NOT acted on (we never confirm a delete the caller did not
    /// request, nor dismiss a sheet/dialog that could be a Save prompt).
    static func reconcilePreflight(
        clearMandatoryNewTrack: Bool = true,
        runtime: AXLogicProElements.Runtime = .production,
        witnessAttempts: Int = 30,
        witnessDelayNanoseconds: UInt64 = 100_000_000
    ) async -> ModalReconcileOutcome {
        await reconcile(
            isDeleteContext: false,
            preflight: true,
            clearMandatoryNewTrack: clearMandatoryNewTrack,
            runtime: runtime,
            witnessAttempts: witnessAttempts,
            witnessDelayNanoseconds: witnessDelayNanoseconds
        )
    }

    /// What a poll asks of a modal reader that may also act (#1077): read only, or read again and
    /// act on what that read finds unless its kind is withheld.
    enum ModalWatchRequest: Sendable, Equatable {
        case observe
        case reconcile(withholding: Set<ModalReconciliation.BlockingModalKind>)
    }

    /// The modal reader an MCU automation press polls with (#1077). `.observe` only reads;
    /// `.reconcile` runs the preflight scope, which clears a one-button informational alert or a
    /// stray menu and never presses Create or confirms a delete, and acts on no withheld kind.
    static func automationModalReconciler(
        runtime: AXLogicProElements.Runtime = .production,
        witnessAttempts: Int = 30,
        witnessDelayNanoseconds: UInt64 = 100_000_000
    ) -> @Sendable (_ request: ModalWatchRequest) async -> ModalReconcileOutcome {
        { request in
            switch request {
            case .observe:
                return observeModalAfterMutation(isDeleteContext: false, runtime: runtime)
            case .reconcile(let withholding):
                return await reconcile(
                    isDeleteContext: false,
                    preflight: true,
                    clearMandatoryNewTrack: false,
                    withholding: withholding,
                    runtime: runtime,
                    witnessAttempts: witnessAttempts,
                    witnessDelayNanoseconds: witnessDelayNanoseconds
                )
            }
        }
    }

    /// At most one direct action per blocker kind across one operation's polls (#346, #1077).
    ///
    /// A poll observes, and calls the executor only for a blocker whose kind nothing has acted on.
    /// The executor then reads again, and that read can find a different kind from the one the
    /// observation saw: a menu observed, an alert raised again by the time the executor looks.
    /// Checking the observed kind alone let that second read press the alert a second time. So the
    /// latch hands the executor every kind already acted on and the executor declines those
    /// itself: the limit holds on the kind actually pressed, not on the kind observed.
    ///
    /// `poll` returns the observation beside the executor's outcome. A blocker the observation saw
    /// is a fact even when the executor's own read then fails, and the caller keeps it.
    struct ModalActionLatch: Sendable {
        /// Kinds the executor may not act on again until `reopen`.
        private(set) var actedKinds: Set<ModalReconciliation.BlockingModalKind> = []
        /// The last outcome in which the executor issued an action on each kind. `reopen` keeps
        /// these: they say what was done, and that stays true.
        private var actions: [ModalReconciliation.BlockingModalKind: ModalReconcileOutcome] = [:]

        mutating func poll(
            observe: () async -> ModalReconcileOutcome,
            reconcile: (_ withholding: Set<ModalReconciliation.BlockingModalKind>) async -> ModalReconcileOutcome
        ) async -> (observed: ModalReconcileOutcome, reconciled: ModalReconcileOutcome?) {
            let observed = await observe()
            guard observed.kind != .none, !actedKinds.contains(observed.kind) else {
                return (observed, nil)
            }
            let reconciled = await reconcile(actedKinds)
            if reconciled.actionAttempted {
                actedKinds.insert(reconciled.kind)
                actions[reconciled.kind] = reconciled
            }
            return (observed, reconciled)
        }

        /// The outcome of the last action issued on `kind`, or nil when nothing acted on it.
        func action(on kind: ModalReconciliation.BlockingModalKind) -> ModalReconcileOutcome? {
            actions[kind]
        }

        /// A complete clean read shows the kinds acted on have closed; a later instance of one may
        /// receive one fresh action.
        mutating func reopen() {
            actedKinds.removeAll()
        }
    }

    private static func reconcile(
        isDeleteContext: Bool,
        preflight: Bool,
        clearMandatoryNewTrack: Bool,
        withholding: Set<ModalReconciliation.BlockingModalKind> = [],
        runtime: AXLogicProElements.Runtime,
        witnessAttempts: Int,
        witnessDelayNanoseconds: UInt64
    ) async -> ModalReconcileOutcome {
        // #453 / #538: actionable AX ELEMENTs are captured with the signals and
        // carried to the executor. `ModalSignals` is the pure core's input and
        // stays string-only, so the elements travel beside it rather than inside
        // it. Re-finding a button through an ordinal window/sheet path can target
        // a different Logic window from the sheet the reader classified.
        let mainWindow = modalMainWindow(runtime: runtime)
        let read = readModalSignalsAndAlertTarget(runtime: runtime, mainWindow: mainWindow)
        let signals = read.signals
        let kind = ModalReconciliation.classify(signals)
        let decision = ModalReconciliation.decide(kind: kind, isDeleteContext: isDeleteContext)

        // At preflight, only the non-destructive blockers are auto-cleared (and
        // the mandatory New Track sheet only when `clearMandatoryNewTrack`); the
        // scoping policy is the pure `preflightShouldPerform`. A withheld kind was already acted on
        // in this operation; this read reports it and does not act on it again.
        if withholding.contains(kind)
            || (preflight
                && !ModalReconciliation.preflightShouldPerform(
                    kind: kind,
                    clearMandatoryNewTrack: clearMandatoryNewTrack
                )) {
            return ModalReconcileOutcome(
                kind: kind,
                decision: decision,
                performed: false,
                unreadableReason: read.unreadableReason,
                sheetScanFailureDetail: read.sheetScanFailureDetail
            )
        }

        let result = await perform(
            decision,
            alertTarget: read.alertTarget,
            strayMenuTarget: read.strayMenuTarget,
            sheet: read.sheet,
            mainWindow: mainWindow,
            createButton: read.createButton,
            createButtonTitle: signals.createButtonTitle,
            deleteButton: read.deleteButton,
            deletePrimaryTitle: signals.deletePrimaryTitle,
            runtime: runtime,
            witnessAttempts: witnessAttempts,
            witnessDelayNanoseconds: witnessDelayNanoseconds
        )
        return ModalReconcileOutcome(
            kind: kind,
            decision: decision,
            performed: result.performed,
            actionAttempted: result.actionAttempted,
            sheetWitness: result.sheetWitness,
            witnessSummary: result.witnessSummary,
            refusal: result.refusal,
            actionFailure: result.actionFailure,
            unreadableReason: read.unreadableReason,
            sheetScanFailureDetail: read.sheetScanFailureDetail
        )
    }

    // MARK: - Signal reader

    struct ModalSignalRead {
        let signals: ModalReconciliation.ModalSignals
        let alertTarget: AXLogicProElements.BlockingDialogTarget?
        let strayMenuTarget: AXUIElement?
        let sheet: AXUIElement?
        let createButton: AXUIElement?
        let deleteButton: AXUIElement?
        /// #883: the sheet's Cancel, resolved by the same LabelSet pass as Create. Only
        /// `dismissOwnedNewTrackSheet` presses it, and only on a New Track sheet an operation owns.
        let cancelButton: AXUIElement?
        let unreadableReason: ModalReadFailure?
        /// #549: see `ModalReconcileOutcome.sheetScanFailureDetail`.
        let sheetScanFailureDetail: ModalSheetScanFailureDetail?

        /// A content classifier may say `.none` while an independent host scan
        /// remains unreadable. Consumers that need a clean observation must use
        /// this alongside the classifier kind.
        var modalObservationIsComplete: Bool {
            unreadableReason == nil
        }
    }

    /// Read the content signals for the current blocker set. Callers that need
    /// to certify a clean observation must use
    /// `readModalSignalsAndAlertTarget`: a content-level `.none` can carry an
    /// unreadable reason when an independent sheet-host scan was incomplete.
    static func readModalSignals(
        runtime: AXLogicProElements.Runtime = .production
    ) -> ModalReconciliation.ModalSignals {
        readModalSignalsAndAlertTarget(runtime: runtime).signals
    }

    /// #453 / #538: the same read, keeping every actionable element so the
    /// executor can act on the element that was classified instead of
    /// re-resolving it through a fresh ordinal AX path.
    static func readModalSignalsAndAlertTarget(
        runtime: AXLogicProElements.Runtime = .production
    ) -> ModalSignalRead {
        readModalSignalsAndAlertTarget(runtime: runtime, mainWindow: modalMainWindow(runtime: runtime))
    }

    private static func readModalSignalsAndAlertTarget(
        runtime: AXLogicProElements.Runtime,
        mainWindow: ModalMainWindowLookup
    ) -> ModalSignalRead {
        switch mainWindow {
        case .absent:
            // No main window is not the same as no sheet. A sheet lives in its parent's `AXSheets`,
            // and that parent is an ordinary window reporting `AXModal == false` — the modality
            // belongs to the sheet, not to the window holding it. Asking only "is this window
            // modal" therefore walks straight past a mandatory New Track sheet, which is exactly
            // the state `project.new` is in between choosing a template and Logic publishing the
            // arrange window. Look for the sheet on the windows that ARE present first.
            switch anyWindowSheetLookup(runtime: runtime) {
            case .found(let sheet):
                return readModalSignals(from: sheet, runtime: runtime)
            case .incomplete(let reason, let detail), .unreadable(let reason, let detail):
                // An unavailable host only retires the clean answer. Keep
                // reading independent blocker sources: an identified dialog or
                // menu is still actionable, and the next outer poll may read
                // this host successfully.
                return readRemainingModalSignals(
                    runtime: runtime,
                    sheetScanFailure: reason,
                    sheetScanFailureDetail: detail
                )
            case .absent:
                return readRemainingModalSignals(runtime: runtime, sheetScanFailure: nil)
            }
        case .unreadable(let reason):
            return unreadableModalSignals(reason: reason)
        case .found(let window):
            let primarySheetScanFailure: ModalReadFailure?
            let primarySheetScanFailureDetail: ModalSheetScanFailureDetail?
            switch firstSheetLookup(
                in: window, maxDepth: 32, runtime: runtime.ax, site: .mainWindowFirstSheetLookup
            ) {
            case .found(let sheet):
                // A sheet already proves this is not a clean pass. It outranks
                // the other blocker kinds, so no action target from another
                // window is carried into this classification.
                return readModalSignals(from: sheet, runtime: runtime)
            case .incomplete(let reason, let detail), .unreadable(let reason, let detail):
                primarySheetScanFailure = reason
                primarySheetScanFailureDetail = detail
            case .absent:
                primarySheetScanFailure = nil
                primarySheetScanFailureDetail = nil
            }

            // `AXMainWindow` identifies the arrange window, not the only
            // possible sheet host. Scan every other window even when the main
            // window's own answer was unavailable: an unreadable search branch
            // may withhold CLEAN, but it must not hide a positively identified
            // New Track sheet on another host.
            var sheetScanFailure = primarySheetScanFailure
            var sheetScanFailureDetail = primarySheetScanFailureDetail
            switch anyWindowSheetLookup(runtime: runtime, excluding: window) {
            case .found(let sheet):
                return readModalSignals(from: sheet, runtime: runtime)
            case .incomplete(let reason, let detail), .unreadable(let reason, let detail):
                if sheetScanFailure == nil {
                    sheetScanFailure = reason
                    sheetScanFailureDetail = detail
                }
            case .absent:
                break
            }
            return readRemainingModalSignals(
                runtime: runtime,
                sheetScanFailure: sheetScanFailure,
                sheetScanFailureDetail: sheetScanFailureDetail
            )
        }
    }

    /// This intentionally reads the app's `AXMainWindow` directly. The general
    /// `mainWindow` helper is a best-effort arrange-window finder and its `nil`
    /// answer is useful to ordinary UI discovery; here a missing or failed main
    /// window read cannot prove that a sheet is absent.
    /// Three outcomes, not two. Collapsing "there is no main window" into "the main window could
    /// not be read" made `project.new` report an unknown blocking sheet during the window it exists
    /// to describe: between choosing a template and Logic publishing the arrange window there IS no
    /// main window, and that is an answer. Only a failed read is unreadable.
    private enum ModalMainWindowLookup {
        case found(AXUIElement)
        case absent
        case unreadable(ModalReadFailure)
    }

    private static func modalMainWindow(
        runtime: AXLogicProElements.Runtime
    ) -> ModalMainWindowLookup {
        guard let app = AXLogicProElements.appRoot(runtime: runtime) else {
            return .unreadable(.appRootUnavailable)
        }
        switch AXHelpers.getAttributeResult(
            app, kAXMainWindowAttribute as String, runtime: runtime.ax
        ) as Result<AXUIElement?, AXHelpers.AXStatusError> {
        case .success(.some(let window)):
            return .found(window)
        case .success(.none):
            return .absent
        case .failure(let error) where axStatusIsDefinitiveAbsence(error):
            return .absent
        case .failure(let error):
            return .unreadable(.mainWindowReadFailed(error))
        }
    }

    private static func modalMainWindowLookup(
        from arrangeWindow: AXLogicProElements.ArrangeWindowRead
    ) -> ModalMainWindowLookup {
        switch arrangeWindow {
        case .found(let window): return .found(window)
        case .absent: return .absent
        case .unreadable: return .unreadable(.mainWindowReadFailed(.malformedAttribute))
        }
    }

    private static func noSheetModalSignals(
        strayMenuOpen: Bool,
        topLevelAlertPresent: Bool = false,
        topLevelAlertButtonCount: Int = 0,
        topLevelAlertPrimaryButton: String = "",
        alertTarget: AXLogicProElements.BlockingDialogTarget? = nil,
        strayMenuTarget: AXUIElement? = nil,
        unreadableReason: ModalReadFailure? = nil,
        sheetScanFailureDetail: ModalSheetScanFailureDetail? = nil
    ) -> ModalSignalRead {
        ModalSignalRead(
            signals: ModalReconciliation.ModalSignals(
                sheetPresent: false,
                sheetDescription: "",
                createButtonPresent: false,
                cancelButtonPresent: false,
                cancelButtonEnabled: false,
                deleteConfirmButtonPresent: false,
                strayMenuOpen: strayMenuOpen,
                topLevelAlertPresent: topLevelAlertPresent,
                topLevelAlertButtonCount: topLevelAlertButtonCount,
                topLevelAlertPrimaryButton: topLevelAlertPrimaryButton,
                createButtonTitle: "",
                cancelButtonTitle: "",
                deletePrimaryTitle: ""
            ),
            alertTarget: alertTarget,
            strayMenuTarget: strayMenuTarget,
            sheet: nil,
            createButton: nil,
            deleteButton: nil,
            cancelButton: nil,
            unreadableReason: unreadableReason,
            sheetScanFailureDetail: sheetScanFailureDetail
        )
    }

    /// An incomplete observation is not a sheet that was seen. Callers that
    /// need fail-closed behaviour key on `unreadableReason`, not on inventing
    /// `unknownSheet`.
    private static func unreadableModalSignals(
        reason: ModalReadFailure? = nil,
        sheetScanFailureDetail: ModalSheetScanFailureDetail? = nil
    ) -> ModalSignalRead {
        noSheetModalSignals(
            strayMenuOpen: false,
            unreadableReason: reason,
            sheetScanFailureDetail: sheetScanFailureDetail
        )
    }

    /// A modal window was observed and could not be classified as a sanctioned
    /// informational alert. That is a real blocker, not an unreadable scan.
    private static func seenUnknownBlockerSignals() -> ModalSignalRead {
        ModalSignalRead(
            signals: ModalReconciliation.ModalSignals(
                sheetPresent: true,
                sheetDescription: "",
                createButtonPresent: false,
                cancelButtonPresent: false,
                cancelButtonEnabled: true,
                deleteConfirmButtonPresent: false,
                strayMenuOpen: false,
                topLevelAlertPresent: false,
                topLevelAlertButtonCount: 0,
                topLevelAlertPrimaryButton: "",
                createButtonTitle: "",
                cancelButtonTitle: "",
                deletePrimaryTitle: ""
            ),
            alertTarget: nil,
            strayMenuTarget: nil,
            sheet: nil,
            createButton: nil,
            deleteButton: nil,
            cancelButton: nil,
            unreadableReason: nil,
            sheetScanFailureDetail: nil
        )
    }

    /// Read blockers independent of the sheet-host scan. A failed sheet-host
    /// answer prevents only the terminal clean conclusion: a positively
    /// identified dialog or stray menu remains actionable, and a later outer
    /// poll may make the unavailable window readable again.
    private static func readRemainingModalSignals(
        runtime: AXLogicProElements.Runtime,
        sheetScanFailure: ModalReadFailure?,
        sheetScanFailureDetail: ModalSheetScanFailureDetail? = nil
    ) -> ModalSignalRead {
        switch topLevelDialogRead(runtime: runtime) {
        case .unreadable(let reason):
            return unreadableModalSignals(reason: reason)
        case .blocking:
            return seenUnknownBlockerSignals()
        case .mandatoryNewTrack(let read):
            return read
        case .deleteConfirm(let read):
            return read
        case .informational(let target):
            return noSheetModalSignals(
                strayMenuOpen: false,
                topLevelAlertPresent: true,
                topLevelAlertButtonCount: target.info.buttonTitles.count,
                topLevelAlertPrimaryButton: target.info.buttonTitles.first ?? "",
                alertTarget: target
            )
        case .none:
            switch strayMenuTargetRead(runtime: runtime) {
            case .selected(let target):
                return noSheetModalSignals(strayMenuOpen: true, strayMenuTarget: target)
            case .none:
                if let sheetScanFailure {
                    // No sheet was observed. A failed host scan with no positive
                    // finding is incomplete, not an `unknownSheet` blocker.
                    // Preserve its provenance so callers retry and keep it out
                    // of every clean-observation gate.
                    return noSheetModalSignals(
                        strayMenuOpen: false,
                        unreadableReason: sheetScanFailure,
                        sheetScanFailureDetail: sheetScanFailureDetail
                    )
                }
                return noSheetModalSignals(strayMenuOpen: false)
            case .unreadable:
                return unreadableModalSignals(reason: .strayMenuReadFailed)
            }
        }
    }

    private static func readModalSignals(
        from sheet: AXUIElement,
        runtime: AXLogicProElements.Runtime
    ) -> ModalSignalRead {
        let description = (AXHelpers.getAttribute(sheet, kAXDescriptionAttribute, runtime: runtime.ax) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // #350: resolve each button's on-screen label ONCE, then match locale-
        // aware against the AXLocalePolicy LabelSets (EN + KO + JA) so Korean and
        // Japanese Logic's localized New Track sheets are recognized, not just
        // the English literals.
        // The resolved elements are threaded to the executor so it presses the
        // REAL localized control rather than re-finding a title under an ordinal
        // window/sheet path.
        let labeled = AXHelpers.findAllDescendants(
            of: sheet, role: kAXButtonRole as String, maxDepth: 6, runtime: runtime.ax
        ).map { (element: $0, label: buttonLabel($0, runtime: runtime.ax)) }

        guard !AXHelpers.walkStopped else { return unreadableModalSignals(reason: .deadlineReached) }
        let createButton = labeled.first { AXLocalePolicy.createButton.matches($0.label, mode: .exact) }
        let cancelButton = labeled.first { AXLocalePolicy.cancelButton.matches($0.label, mode: .exact) }
        // Delete-confirm primary: localized LabelSet (EN only today) OR the
        // structural English `Delete ` prefix. The KO title is unverified, so an
        // unrecognized KO sheet remains fail-closed; no keyboard fallback is sent.
        let deleteButton = labeled.first {
            AXLocalePolicy.deleteTracksPrimaryButton.matches($0.label, mode: .exact)
                || $0.label.hasPrefix(AXLocalePolicy.deletePrefix)
        }
        // Fail-closed default: an unreadable enabled state is treated as ENABLED
        // so a normal cancelable sheet is never mistaken for the mandatory one
        // (which would auto-click "Create" — a side effect we must not guess).
        let cancelEnabled: Bool = cancelButton
            .flatMap { AXHelpers.getAttribute($0.element, kAXEnabledAttribute, runtime: runtime.ax) as Bool? }
            ?? true

        return ModalSignalRead(signals: ModalReconciliation.ModalSignals(
            // `sheetPresent` means "a modal container was read HERE", not "an `AXSheet` exists". This
            // function is handed the container directly, so the answer is unconditionally true for
            // whatever it was pointed at — including a top-level `AXWindow`/`AXDialog`, which is what
            // #545's delete confirmation actually is. The name predates the measurement that Logic never
            // vends `AXSheets` at all (`-25205` for that attribute, always), and reading it as a literal
            // sheet test is exactly the inference that produced #545's first, wrong root cause: a fix
            // aimed at sheet button labels, six passing tests, and no effect on the running path.
            // `classify` gates `.deleteConfirm` behind this flag, so a reader who takes the name at face
            // value concludes top-level dialogs cannot reach that case. They can, and live evidence
            // shows they do.
            sheetPresent: true,
            sheetDescription: description,
            createButtonPresent: createButton != nil,
            cancelButtonPresent: cancelButton != nil,
            cancelButtonEnabled: cancelEnabled,
            deleteConfirmButtonPresent: deleteButton != nil,
            strayMenuOpen: false,
            topLevelAlertPresent: false,
            topLevelAlertButtonCount: 0,
            topLevelAlertPrimaryButton: "",
            createButtonTitle: createButton?.label ?? "",
            cancelButtonTitle: cancelButton?.label ?? "",
            deletePrimaryTitle: deleteButton?.label ?? ""
        // A sheet outranks a top-level alert, so no alert target is carried here:
        // the alert branch above is the only one that can reach the acknowledge
        // executor, and handing back a target on this path would let a future
        // caller act on a dialog this pass deliberately did not classify.
        ),
        alertTarget: nil,
        strayMenuTarget: nil,
        sheet: sheet,
        createButton: createButton?.element,
        deleteButton: deleteButton?.element,
        cancelButton: cancelButton?.element,
        unreadableReason: nil,
        sheetScanFailureDetail: nil)
    }

    /// A complete top-level scan can find an auto-acknowledgeable AXDialog, a
    /// different blocking dialog (notably AXSystemDialog), no dialog, or fail.
    /// The latter two must never be conflated: only `.none` participates in a
    /// clean State-A observation.
    private enum TopLevelDialogRead {
        case none
        /// A modal window can host the same mandatory New Track controls as an
        /// `AXSheet`. Container shape is not a safety discriminator here: the
        /// classifier receives the controls and description it actually read.
        case mandatoryNewTrack(ModalSignalRead)
        /// #545: a track-delete confirmation Logic presents as a top-level modal WINDOW rather than a
        /// sheet. Same treatment as `mandatoryNewTrack` above and for the same reason — its contents are
        /// classifiable, so reducing it to the generic fail-closed blocker throws away what was read.
        case deleteConfirm(ModalSignalRead)
        case informational(AXLogicProElements.BlockingDialogTarget)
        case blocking
        case unreadable(ModalReadFailure)
    }

    /// Read every top-level window with a status-preserving `AXModal` lookup.
    /// Modality decides whether a window blocks; its subrole only determines
    /// whether this reconciler can classify it as an actionable informational
    /// alert or must retain it as an unknown blocker. An unreadable `AXWindows`
    /// list cannot be replaced with focused/main-window best-effort discovery:
    /// that would leave other top-level modals unexamined and falsely certify a
    /// clean blocker set.
    private static func topLevelDialogRead(
        runtime: AXLogicProElements.Runtime
    ) -> TopLevelDialogRead {
        guard let app = AXLogicProElements.appRoot(runtime: runtime) else {
            return .unreadable(.appRootUnavailable)
        }
        switch AXHelpers.getAXUIElementArrayRead(
            app, kAXWindowsAttribute as String, runtime: runtime.ax
        ) {
        case .success(.elements(let windows)):
            return topLevelDialogRead(in: windows, runtime: runtime)
        case .success(.absent), .success(.malformed):
            // AXWindows does not use an absent or non-array success value to
            // establish an empty search space. The raw decoder distinguishes
            // this from a CFArray whose Swift `[AXUIElement]` bridge failed.
            return .unreadable(.axWindowsPayloadUninterpretable)
        case .failure(let error):
            // `noValue` (-25212) is not treated as "the app has zero windows".
            // AX statuses can lie during a Logic rebuild (measured live for
            // -25202 on a bound sheet, #538) and there is no fallback tree to
            // search here the way `AXSheets` has one: mistaking a transient
            // noValue for a genuinely empty window list would certify a clean
            // blocker set while a real window — and a sheet on it — still
            // exists. Every failure, including noValue, retires this poll as
            // unreadable so the caller retries instead of certifying absence.
            return .unreadable(.axWindowsReadFailed(error))
        }
    }

    private static func topLevelDialogRead(
        in windows: [AXUIElement],
        runtime: AXLogicProElements.Runtime
    ) -> TopLevelDialogRead {
        var firstBlockingDialog: (element: AXUIElement, subrole: String)?
        // A window whose AXModal cannot be read does not end the scan: a blocker in a later
        // window must still be seen. Unreadable is the answer only when nothing blocks.
        var unreadableWindow: ModalReadFailure?
        for window in windows {
            // #1063: Logic lists the tooltip under a resting pointer among its
            // AXWindows (measured: AXModal -25205). A tooltip cannot hold input,
            // so an entry whose role is READ as AXHelpTag leaves the scan
            // whatever its AXModal answers — a failure, a successful nil, or
            // true. What AXModal says is never what excludes it. An explicit
            // false leaves without a role read, as every ordinary window does.
            switch AXHelpers.getAttributeResult(
                window, kAXModalAttribute as String, runtime: runtime.ax
            ) as Result<Bool?, AXHelpers.AXStatusError> {
            case .success(.some(false)):
                continue
            case .success(.none):
                if windowRoleReadsAsHelpTag(window, runtime: runtime.ax) { continue }
                // `AXModal` is recommended rather than required. A successful
                // nil is also what the typed helper produces for a malformed
                // payload, so neither establishes that this window is non-modal.
                if unreadableWindow == nil {
                    unreadableWindow = .topLevelWindowModalReadFailed(.malformedAttribute)
                }
                continue
            case .failure(let error):
                if windowRoleReadsAsHelpTag(window, runtime: runtime.ax) { continue }
                // Missing `AXModal` is likewise not an explicit false. Unlike
                // AXSheets, -25205/-25212 cannot be treated as structural
                // absence here without guessing that an unobservable window is
                // non-modal and letting it certify State A. That still holds for
                // every entry not identified above, including one whose role
                // read failed or came back as a successful nil.
                if unreadableWindow == nil {
                    unreadableWindow = .topLevelWindowModalReadFailed(error)
                }
                continue
            case .success(.some(true)):
                if windowRoleReadsAsHelpTag(window, runtime: runtime.ax) { continue }
            }

            // `AXModal == true` on an entry not identified above as a help tag
            // — including one whose role read failed or came back nil — is
            // already enough to make this window block.
            // Retain the same status-preserving subrole value for the exclusion
            // and alert-target paths; asking the best-effort API again here used
            // to turn a confirmed AXDialog into a clean observation on a transient
            // `cannotComplete` response.
            switch AXHelpers.getAttributeResult(
                window, kAXSubroleAttribute as String, runtime: runtime.ax
            ) as Result<String?, AXHelpers.AXStatusError> {
            case .success(let subrole):
                let knownSubrole = subrole ?? ""
                guard AXLogicProElements.isBlockingModalWindow(
                    window,
                    observedSubrole: subrole,
                    runtime: runtime.ax
                ) else { continue }
                // Some Logic builds present New Track as a top-level modal
                // window instead of an AXSheet. It has the same structural
                // signals and direct Create element, so classify its contents
                // before reducing an otherwise unfamiliar modal window to the
                // generic fail-closed blocker. Non-matching modals still take
                // that blocker path below.
                let modalRead = readModalSignals(from: window, runtime: runtime)
                switch ModalReconciliation.classify(modalRead.signals) {
                case .mandatoryNewTrack:
                    return .mandatoryNewTrack(modalRead)
                case .deleteConfirm:
                    // #545: Logic raises "Delete Track and Regions?" / "Delete Track and Cells?" as a
                    // top-level AXDialog, not a sheet. Without this it fell through to the generic
                    // blocker, was classified `unknownSheet`, and — the part that actually hurt — was
                    // LEFT ON SCREEN, after which every later operation in any surface returned State C
                    // until a human clicked it. Acting on it is still gated downstream: `decide` confirms
                    // only when `isDeleteContext` is true, and preflight never acts on `.deleteConfirm`,
                    // so this cannot press Delete on a dialog this server did not ask for.
                    return .deleteConfirm(modalRead)
                default:
                    break
                }
                if firstBlockingDialog == nil {
                    firstBlockingDialog = (window, knownSubrole)
                }
            case .failure(let error) where axStatusIsDefinitiveAbsence(error):
                if firstBlockingDialog == nil {
                    firstBlockingDialog = (window, "")
                }
            case .failure:
                // We cannot name the modal kind, but AXModal already proved that
                // it blocks. This remains a blocker rather than an unreadable
                // answer or, worse, a clean one.
                return .blocking
            }
        }
        guard let firstBlockingDialog else {
            if let unreadableWindow { return .unreadable(unreadableWindow) }
            return .none
        }
        // A blocker seen in a scan that could not read every window is still a blocker, and it
        // is not one this server may acknowledge.
        if unreadableWindow != nil { return .blocking }
        guard firstBlockingDialog.subrole == (kAXDialogSubrole as String),
              let target = AXLogicProElements.blockingDialogTarget(
                firstBlockingDialog.element,
                observedSubrole: firstBlockingDialog.subrole,
                runtime: runtime
              ),
              target.info.role == (kAXDialogSubrole as String)
        else {
            // Includes AXSystemDialog and any dialog whose identity/buttons
            // cannot be safely bound to the single-button acknowledge path.
            return .blocking
        }
        return .informational(target)
    }

    private enum SheetLookup {
        case found(AXUIElement)
        case absent
        /// #549: `detail` names the exact node/scan/attribute behind `reason` when the failure
        /// originated in the sheet scan itself. `nil` IS reachable and is the correct value for the
        /// failures that arise before the walk begins — `appRootUnavailable`,
        /// `axWindowsPayloadUninterpretable`, `axWindowsReadFailed` — which have no node to name. Do not
        /// force-unwrap it.
        case incomplete(ModalReadFailure, ModalSheetScanFailureDetail?)
        case unreadable(ModalReadFailure, ModalSheetScanFailureDetail?)
    }

    /// Status-preserving sheet lookup used for classification and for a clean
    /// State-A gate. A malformed successful payload, ANY failed `AXWindows`
    /// read (including `noValue`), or a reached depth cap is *not* absence —
    /// there is no fallback tree to search here if the window list itself was
    /// misread, unlike `AXSheets` below a resolved host.
    /// Every window the app currently vends, asked for a sheet. Used when
    /// `AXMainWindow` is absent and to complete a main-window host scan: the
    /// sheet is still attached to one of them, and its host is not itself modal.
    private static func anyWindowSheetLookup(
        runtime: AXLogicProElements.Runtime,
        excluding excludedWindow: AXUIElement? = nil
    ) -> SheetLookup {
        guard let app = AXLogicProElements.appRoot(runtime: runtime) else {
            // No sheet-tree node was ever reached, so there is nothing for
            // #549's `ModalSheetScanFailureDetail` to name.
            return .unreadable(.appRootUnavailable, nil)
        }
        let windows: [AXUIElement]
        switch AXHelpers.getAXUIElementArrayRead(
            app, kAXWindowsAttribute as String, runtime: runtime.ax
        ) {
        case .success(.elements(let observed)):
            windows = observed
        case .success(.absent), .success(.malformed):
            // A raw absent/non-array AXWindows result cannot prove no other
            // sheet host exists. Keep its distinct diagnostic cause instead of
            // laundering it into a clean empty list.
            return .unreadable(.axWindowsPayloadUninterpretable, nil)
        case .failure(let error):
            // `noValue` is not "the app has zero windows" — AX statuses can
            // lie during a rebuild, and a real window (holding a real sheet)
            // can exist behind a transiently unreadable AXWindows call. Every
            // failure, noValue included, must not be laundered into "no other
            // hosts".
            return .unreadable(.axWindowsReadFailed(error), nil)
        }
        var incompleteReason: ModalReadFailure?
        var incompleteDetail: ModalSheetScanFailureDetail?
        var unreadableReason: ModalReadFailure?
        var unreadableDetail: ModalSheetScanFailureDetail?
        for window in windows {
            guard excludedWindow.map({ !CFEqual(window, $0) }) ?? true else { continue }
            switch firstSheetLookup(
                in: window, maxDepth: 32, runtime: runtime.ax, site: .anyWindowSheetLookup
            ) {
            case .found(let sheet):
                return .found(sheet)
            case .unreadable(let reason, let detail):
                // This window cannot contribute to a clean scan, but it must
                // not stop a later window from contributing a real sheet.
                // Preserve the first unavailable answer for the no-sheet exit.
                if unreadableReason == nil {
                    unreadableReason = reason
                    unreadableDetail = detail
                }
            case .incomplete(let reason, let detail):
                if incompleteReason == nil {
                    incompleteReason = reason
                    incompleteDetail = detail
                }
            case .absent:
                continue
            }
        }
        if let unreadableReason { return .unreadable(unreadableReason, unreadableDetail) }
        return incompleteReason.map { .incomplete($0, incompleteDetail) } ?? .absent
    }

    /// LB-48: on a fresh project the arrange window's AX tree is deep enough that the full
    /// descendant walk outlasts a 25 s command deadline. A caller that needs only "is a sheet
    /// attached to a window" (set_tempo's modal gate) scopes the lookup to where an AppKit sheet
    /// attaches: the window's `AXSheets` and its direct children.
    @TaskLocal static var directSheetChildrenOnly = false

    private static func firstSheetLookup(
        in window: AXUIElement,
        maxDepth: Int,
        runtime: AXHelpers.Runtime,
        site: ModalSheetScanFailureDetail.Site
    ) -> SheetLookup {
        let maxDepth = directSheetChildrenOnly ? 1 : maxDepth
        // Live measurement on Logic shows `AXSheets` is unsupported (-25205,
        // zero elements) both while idle and while the mandatory New Track
        // sheet is visible; that sheet appears beneath the Tracks window's
        // `AXChildren` instead. Keep a valid non-empty AXSheets value as a
        // cheap positive for AX variants that do vend it, but never let this
        // non-authoritative read veto the descendant traversal.
        switch AXHelpers.getAttributeResult(window, "AXSheets", runtime: runtime) as Result<AnyObject?, AXHelpers.AXStatusError> {
        case .success(.some(let value)):
            if CFGetTypeID(value) == CFArrayGetTypeID() {
                for candidate in AXHelpers.decodeChildrenArray(value) {
                    switch AXHelpers.getAttributeResult(
                        candidate, kAXRoleAttribute as String, runtime: runtime
                    ) as Result<String?, AXHelpers.AXStatusError> {
                    case .success(.some(let role)) where role == (kAXSheetRole as String):
                        return .found(candidate)
                    case .failure, .success:
                        // A failure while searching says this node is not a
                        // candidate. It is not a verdict on the rest of the tree.
                        // Deliberately not surfaced as a `ModalReadFailure`:
                        // this non-authoritative cheap-positive check always
                        // falls through to the authoritative descendant
                        // traversal below, unchanged from before #549.
                        continue
                    }
                }
            }
        case .failure, .success(.none):
            break
        }
        return findSheetDescendantLookup(in: window, maxDepth: maxDepth, runtime: runtime, site: site)
    }


    /// Two AX statuses are structural absence answers for the calls that use
    /// them: `attributeUnsupported` (-25205) means an element does not vend an
    /// attribute, and `noValue` (-25212) means it has none. Other statuses
    /// leave that particular observation unreadable. `AXSheets` deliberately
    /// does not use this distinction: its result is never authoritative and
    /// always falls through to the descendant traversal above.
    private static func axStatusIsDefinitiveAbsence(_ error: AXHelpers.AXStatusError) -> Bool {
        error.raw == AXError.attributeUnsupported.rawValue || error.raw == AXError.noValue.rawValue
    }

    /// #1063: whether an `AXWindows` entry is a tooltip, by its role as READ. Only a successful read
    /// that names `AXHelpTag` answers yes. A failed role read, or a successful nil (which is also what
    /// a malformed payload produces), identifies nothing and answers no, so the entry's `AXModal`
    /// answer still decides for it: unreadable when that answer is missing, a blocker when it is
    /// true. Measured on Logic: the tooltip entry answers
    /// `AXModal` and `AXSubrole` -25205 and `AXTitle` -25212 beside two windows reporting
    /// `AXModal` false; the live harness skips the same entry (`Scripts/livekit/evidence.py`
    /// `_is_help_tag`).
    static func windowRoleReadsAsHelpTag(
        _ window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Bool {
        switch AXHelpers.getAttributeResult(
            window, kAXRoleAttribute as String, runtime: runtime
        ) as Result<String?, AXHelpers.AXStatusError> {
        case .success(.some(let role)):
            return role == (kAXHelpTagRole as String)
        case .success(.none), .failure:
            return false
        }
    }

    /// `invalidUIElement` (-25202) on the EXACT element a bound witness reads
    /// is not a generic read failure: it is the only signal macOS gives that
    /// that specific AX element has been destroyed. Measured live (#538): a
    /// bound New Track sheet returned exactly this status on every one of 30
    /// follow-up polls after the Create press, and no other status ever
    /// produced `.gone`, so the witness could never observe the sheet close.
    ///
    /// This is scoped to the bound element ONLY. It answers "is the thing
    /// this run pressed Create on / acknowledged / escaped gone" — it does
    /// NOT answer "is no blocker present now": Logic can invalidate the
    /// captured element while a different AXSheet/AXDialog/menu is still
    /// live, so that second question is left entirely to the separate,
    /// complete blocker-set scan (`completeModalReadIsClear`,
    /// `ModalReconcileWitnessSummary.blockerSetClear`). Every other status —
    /// `cannotComplete` (-25204), `failure` (-25200), etc. — means the read
    /// did not answer, not that the element was destroyed, and must stay
    /// `.unreadable` so the poll can retry.
    private static func axStatusIsBoundElementGone(_ error: AXHelpers.AXStatusError) -> Bool {
        error.raw == AXError.invalidUIElement.rawValue
    }

    /// #549: roles this scan will not treat as a possible sheet host. A failed `AXChildren` read on one
    /// of these does not withhold the absence answer.
    ///
    /// The justification is SEMANTIC, not structural: AppKit attaches a sheet to a window, not to a
    /// table cell. It is worth being exact about that, because this repository documents Logic's Marker
    /// List `AXCell` as a container that nests further groups and cells
    /// (`AXLogicProElements+Markers.swift`), so "an AXCell contains nothing" would simply be false. The
    /// claim is narrower: nothing a sheet can attach to lives under one. Keyed on role because
    /// `AXRole` is a non-localized constant, unlike titles and `AXRoleDescription` — a label-based
    /// exclusion would silently stop working on a non-English Logic, which is the defect class of #519
    /// and #523. One entry, the one that was measured.
    private static let rolesThatCannotHostASheet: Set<String> = [kAXCellRole as String]

    /// Containers whose subtree is not walked by the sheet scan (#1939). Their own role is still read
    /// in the direct-child pass, so a sheet that is a SIBLING of one is still found; a sheet published
    /// INSIDE one is not. This departs from the rule above ("adding a role requires its own live
    /// measurement") on purpose, and says what it rests on: AppKit attaches a sheet to a window, not
    /// to a row or cell, and no sheet has been observed under any of these roles. Only AXRow and AXCell
    /// were counted live; the other five are the containers those rows and cells live in.
    ///
    /// Measured 2026-12-19, Logic 13.0 fr-FR, default template with the Library open: the arrange
    /// window held 1441 AXRow and 5761 AXCell elements (one JXA census of the window took 14-19 s),
    /// and `transport.set_tempo` spent its whole 25 s deadline inside this walk before its write (State
    /// B `effect_unknown_after_timeout`). With the Library closed the same call was State A in 0.6 s.
    /// A table nested deeper than the depth cap no longer makes the observation incomplete, because
    /// it is not entered at all.
    ///
    /// Since an AXCell is never descended into, the `rolesThatCannotHostASheet` branch below is no
    /// longer reached by this walk; it is kept as a second line for any caller that enters the walk at
    /// a cell.
    private static let rolesNotWalkedForSheets: Set<String> = [
        kAXRowRole as String, kAXCellRole as String, kAXColumnRole as String,
        kAXTableRole as String, kAXOutlineRole as String, kAXListRole as String, kAXBrowserRole as String,
    ]

    /// Searches one level before descending through the fallback tree. A sheet
    /// is normally a direct `AXChildren` child of its host, so inspecting the
    /// direct roles first avoids spending the scan inside unrelated siblings
    /// before reaching it. An unreadable branch retires only that branch: later
    /// siblings can still positively identify a sheet. If none do, retain the
    /// first failure so a partial tree cannot prove that a sheet is absent.
    /// - Parameters:
    ///   - site: which top-level scan is asking. Passed through unchanged at
    ///     the entry call; every RECURSIVE call below passes
    ///     `.recursiveDescendantWalk` instead, so a failure at the window's
    ///     own direct children is attributed to whichever caller invoked this
    ///     scan, and a failure any deeper is attributed to the generic walk.
    ///   - ancestorPath: the root-to-`element` ordinal path accumulated so
    ///     far, for #549's `ModalSheetScanFailureDetail.path`.
    ///   - elementRole: `element`'s own role, when already known (nil only
    ///     for the initial window-root call, whose role this scan never
    ///     independently reads).
    private static func findSheetDescendantLookup(
        in element: AXUIElement,
        maxDepth: Int,
        runtime: AXHelpers.Runtime,
        site: ModalSheetScanFailureDetail.Site,
        ancestorPath: [ModalSheetScanFailureDetail.PathStep] = [],
        elementRole: String? = nil
    ) -> SheetLookup {
        if AXHelpers.walkStopped {
            return .incomplete(
                .deadlineReached,
                ModalSheetScanFailureDetail(
                    site: site, attribute: .depthCapped, subjectRole: elementRole, path: ancestorPath
                )
            )
        }
        guard maxDepth > 0 else {
            // In the direct-children scope a deeper node is outside the question, not unread.
            if directSheetChildrenOnly { return .absent }
            return .incomplete(
                .descendantTraversalDepthCap,
                ModalSheetScanFailureDetail(
                    site: site,
                    attribute: .depthCapped,
                    subjectRole: elementRole,
                    path: ancestorPath
                )
            )
        }
        switch AXHelpers.childrenResult(element, runtime: runtime) {
        case .failure(let error):
            // A node with no children is an answer: nothing here, keep looking elsewhere.
            guard !axStatusIsDefinitiveAbsence(error) else { return .absent }
            // #549: a node that CANNOT host a sheet contributes nothing to this question, so failing to
            // read its children is not a gap in the search — asking it was the mistake.
            //
            // Measured: one `AXCell` inside the Marker List's table answers `AXChildren` with -25200 on
            // every read. Because one unreadable node anywhere made the whole verdict `.unreadable`,
            // `track.create` and `track.delete` could not certify State A on any project that has a
            // marker while the Marker List is open — an ordinary working state. Verified by intervention
            // in both directions with the window left open throughout: delete the marker and the node and
            // the failure both vanish; recreate it and both return.
            //
            // The exclusion is by ROLE, not by depth. "A sheet is a direct child of its window" is an
            // observation from one measurement that a future Logic layout change would silently break;
            // "an AXCell cannot host a sheet" is true independent of tree shape. The set is deliberately
            // one role — the one that was measured. Adding to it requires its own live measurement, and
            // excluding a node that COULD host a sheet would trade a withheld State A for a false one.
            if let elementRole, rolesThatCannotHostASheet.contains(elementRole) {
                return .absent
            }
            return .unreadable(
                .windowSheetReadFailed(error),
                ModalSheetScanFailureDetail(
                    site: site,
                    attribute: .children,
                    subjectRole: elementRole,
                    path: ancestorPath
                )
            )
        case .success(let children):
            var incompleteReason: ModalReadFailure?
            var incompleteDetail: ModalSheetScanFailureDetail?
            var unreadableReason: ModalReadFailure?
            var unreadableDetail: ModalSheetScanFailureDetail?
            var nonSheetChildren: [(element: AXUIElement, role: String?, index: Int)] = []

            // The measured New Track sheet is a direct child of the arrange
            // window. Give each direct child a chance to identify itself before
            // walking below a readable sibling; several unrelated direct nodes
            // can reject `AXRole` with -25200.
            for (index, child) in children.enumerated() {
                switch AXHelpers.getAttributeResult(child, kAXRoleAttribute as String, runtime: runtime) as Result<String?, AXHelpers.AXStatusError> {
                case .failure(let error):
                    // A failed role read makes this child an unreadable
                    // candidate, not a verdict on its siblings. Preserve the
                    // first status for the no-sheet exit, then keep scanning.
                    if unreadableReason == nil {
                        unreadableReason = .windowSheetReadFailed(error)
                        unreadableDetail = ModalSheetScanFailureDetail(
                            site: site,
                            attribute: .role,
                            // The failing child's own role is exactly what
                            // this read could not establish.
                            subjectRole: nil,
                            path: ancestorPath + [.init(parentRole: elementRole, childIndex: index)]
                        )
                    }
                    continue
                case .success(let role):
                    if role == (kAXSheetRole as String) {
                        return .found(child)
                    }
                    nonSheetChildren.append((child, role, index))
                }
            }

            // Only descend after the direct-child pass did not find a sheet.
            for (child, role, index) in nonSheetChildren {
                if let role, rolesNotWalkedForSheets.contains(role) { continue }
                switch findSheetDescendantLookup(
                    in: child,
                    maxDepth: maxDepth - 1,
                    runtime: runtime,
                    site: .recursiveDescendantWalk,
                    ancestorPath: ancestorPath + [.init(parentRole: elementRole, childIndex: index)],
                    elementRole: role
                ) {
                case .found(let sheet):
                    return .found(sheet)
                case .unreadable(let reason, let detail):
                    // This sub-branch was not fully searchable, but another
                    // sibling can still carry the sheet we need to classify.
                    if unreadableReason == nil {
                        unreadableReason = reason
                        unreadableDetail = detail
                    }
                case .incomplete(let reason, let detail):
                    if incompleteReason == nil {
                        incompleteReason = reason
                        incompleteDetail = detail
                    }
                case .absent:
                    continue
                }
            }
            if let unreadableReason { return .unreadable(unreadableReason, unreadableDetail) }
            return incompleteReason.map { .incomplete($0, incompleteDetail) } ?? .absent
        }
    }

    /// Collect and log every post-action poll. This deliberately does not alter
    /// `performed`: #538 needs this evidence before choosing an observation that
    /// can truthfully replace an action-result acknowledgement.
    static func boundSheetWitnessObservation(
        _ sheet: AXUIElement,
        runtime: AXLogicProElements.Runtime = .production
    ) -> ModalSheetWitnessObservation {
        switch AXHelpers.getAttributeResult(sheet, kAXRoleAttribute as String, runtime: runtime.ax) as Result<String?, AXHelpers.AXStatusError> {
        case .success(_):
            return .present
        case .failure(let error) where axStatusIsBoundElementGone(error):
            // See axStatusIsBoundElementGone: an invalidated element identity
            // IS the closure signal for the sheet this run pressed Create on.
            // This does not claim no sheet of this kind exists — a
            // replacement AXSheet can still be a child of the arrange
            // window — only that the bound one is gone.
            return .gone
        case .failure(let error):
            // A read failure that is not "this exact element is gone"
            // retires this poll without claiming closure.
            return .unreadable(.sheet(error))
        }
    }

    static func pollBoundSheetWitness(
        _ sheet: AXUIElement,
        runtime: AXLogicProElements.Runtime = .production,
        observationAttempts: Int = 30,
        observationDelayNanoseconds: UInt64 = 100_000_000
    ) async -> [ModalSheetWitnessPoll] {
        let attempts = max(1, observationAttempts)
        var polls: [ModalSheetWitnessPoll] = []
        for index in 1...attempts {
            let poll = ModalSheetWitnessPoll(
                index: index,
                observation: boundSheetWitnessObservation(sheet, runtime: runtime)
            )
            polls.append(poll)
            Log.info(
                "modal_sheet_witness poll=\(poll.index) status=\(poll.diagnosticLabel)",
                subsystem: .ax
            )
            if poll.observation == .gone { break }
            if index < attempts {
                try? await Task.sleep(nanoseconds: observationDelayNanoseconds)
            }
        }
        return polls
    }

    /// A top-level-alert witness stays on the alert element captured by the
    /// classifier. A fresh "is any AXDialog present?" scan can call a replacement
    /// AXSystemDialog or floating modal "gone" while another blocker remains.
    enum ModalTopLevelAlertWitnessObservation: Sendable, Equatable {
        case present
        case gone
        case unreadable(ModalTopLevelAlertWitnessReadFailure)

        var diagnosticLabel: String {
            switch self {
            case .present: return "present"
            case .gone: return "gone"
            case .unreadable(let failure): return "unreadable_\(failure.diagnosticLabel)"
            }
        }
    }

    enum ModalTopLevelAlertWitnessReadFailure: Sendable, Equatable {
        case alertModal(AXHelpers.AXStatusError)

        var diagnosticLabel: String {
            switch self {
            case .alertModal(let error): return "alert_modal_\(error.diagnosticLabel)"
            }
        }
    }

    static func boundTopLevelAlertWitnessObservation(
        _ alert: AXUIElement,
        runtime: AXLogicProElements.Runtime = .production
    ) -> ModalTopLevelAlertWitnessObservation {
        switch AXHelpers.getAttributeResult(
            alert, kAXModalAttribute as String, runtime: runtime.ax
        ) as Result<Bool?, AXHelpers.AXStatusError> {
        case .success(.some):
            // The captured identity remains readable. Whether it now says true
            // or false, it did not disappear; only the complete follow-up scan
            // decides whether any blocker remains.
            return .present
        case .success(.none):
            return .unreadable(.alertModal(.malformedAttribute))
        case .failure(let error) where axStatusIsBoundElementGone(error):
            // Same shape as the sheet witness: the bound alert element itself
            // was destroyed. Whether some other blocker is present now is a
            // question only the complete blocker-set scan can answer.
            return .gone
        case .failure(let error):
            return .unreadable(.alertModal(error))
        }
    }

    /// A menu witness uses AXMenuBar → children → AXSelected. Both an absent
    /// menu-bar attribute and childless menu bar are structural answers: no menu
    /// can be open there. A non-absence status on any required read is retained
    /// as unreadable instead of being flattened to `gone`.
    enum ModalStrayMenuWitnessObservation: Sendable, Equatable {
        case present
        case gone
        case unreadable(ModalStrayMenuWitnessReadFailure)

        var diagnosticLabel: String {
            switch self {
            case .present: return "present"
            case .gone: return "gone"
            case .unreadable(let failure): return "unreadable_\(failure.diagnosticLabel)"
            }
        }
    }

    enum ModalStrayMenuWitnessReadFailure: Sendable, Equatable {
        case appRootUnavailable
        case menuBar(AXHelpers.AXStatusError)
        case menuChildren(AXHelpers.AXStatusError)
        case menuItemSelected(AXHelpers.AXStatusError)

        var diagnosticLabel: String {
            switch self {
            case .appRootUnavailable: return "app_root"
            case .menuBar(let error): return "menu_bar_\(error.diagnosticLabel)"
            case .menuChildren(let error): return "menu_children_\(error.diagnosticLabel)"
            case .menuItemSelected(let error): return "menu_item_selected_\(error.diagnosticLabel)"
            }
        }
    }

    private enum StrayMenuTargetRead {
        case selected(AXUIElement)
        case none
        case unreadable(ModalStrayMenuWitnessReadFailure)
    }

    private static func strayMenuTargetRead(
        runtime: AXLogicProElements.Runtime
    ) -> StrayMenuTargetRead {
        guard let app = AXLogicProElements.appRoot(runtime: runtime) else {
            return .unreadable(.appRootUnavailable)
        }
        switch AXHelpers.getAttributeResult(app, kAXMenuBarAttribute as String, runtime: runtime.ax) as Result<AXUIElement?, AXHelpers.AXStatusError> {
        case .success(.none):
            return .none
        case .success(.some(let menuBar)):
            switch AXHelpers.childrenResult(menuBar, runtime: runtime.ax) {
            case .failure(let error) where axStatusIsDefinitiveAbsence(error):
                return .none
            case .failure(let error):
                return .unreadable(.menuChildren(error))
            case .success(let items):
                for item in items {
                    switch AXHelpers.getAttributeResult(item, kAXSelectedAttribute as String, runtime: runtime.ax) as Result<Bool?, AXHelpers.AXStatusError> {
                    case .success(.some(true)):
                        return .selected(item)
                    case .success(.some(false)):
                        continue
                    case .success(.none):
                        return .unreadable(.menuItemSelected(.malformedAttribute))
                    case .failure(let error) where axStatusIsDefinitiveAbsence(error):
                        continue
                    case .failure(let error):
                        return .unreadable(.menuItemSelected(error))
                    }
                }
                return .none
            }
        case .failure(let error) where axStatusIsDefinitiveAbsence(error):
            return .none
        case .failure(let error):
            return .unreadable(.menuBar(error))
        }
    }

    static func boundStrayMenuWitnessObservation(
        _ menuItem: AXUIElement,
        runtime: AXLogicProElements.Runtime = .production
    ) -> ModalStrayMenuWitnessObservation {
        switch AXHelpers.getAttributeResult(
            menuItem, kAXSelectedAttribute as String, runtime: runtime.ax
        ) as Result<Bool?, AXHelpers.AXStatusError> {
        case .success(.some(true)):
            return .present
        case .success(.some(false)):
            return .gone
        case .success(.none):
            return .unreadable(.menuItemSelected(.malformedAttribute))
        case .failure(let error) where axStatusIsBoundElementGone(error):
            // Same shape as the sheet witness: the bound menu item element
            // itself was destroyed, which is the closure signal for THIS
            // stray menu. A different menu being open is left to the
            // complete blocker-set scan.
            return .gone
        case .failure(let error):
            return .unreadable(.menuItemSelected(error))
        }
    }

    private static func pollBoundTopLevelAlertWitness(
        _ alert: AXUIElement?,
        runtime: AXLogicProElements.Runtime,
        observationAttempts: Int,
        observationDelayNanoseconds: UInt64
    ) async -> ModalReconcileWitnessSummary {
        guard let alert else {
            return ModalReconcileWitnessSummary(labels: ["unreadable_alert_target"])
        }
        let attempts = max(1, observationAttempts)
        var labels: [String] = []
        for index in 1...attempts {
            let observation = boundTopLevelAlertWitnessObservation(alert, runtime: runtime)
            labels.append(observation.diagnosticLabel)
            Log.info("modal_alert_witness poll=\(index) status=\(observation.diagnosticLabel)", subsystem: .ax)
            if observation == .gone { break }
            if index < attempts {
                try? await Task.sleep(nanoseconds: observationDelayNanoseconds)
            }
        }
        return ModalReconcileWitnessSummary(labels: labels)
    }

    private static func pollBoundStrayMenuWitness(
        _ menuItem: AXUIElement?,
        runtime: AXLogicProElements.Runtime,
        observationAttempts: Int,
        observationDelayNanoseconds: UInt64
    ) async -> ModalReconcileWitnessSummary {
        guard let menuItem else {
            return ModalReconcileWitnessSummary(labels: ["unreadable_menu_target"])
        }
        let attempts = max(1, observationAttempts)
        var labels: [String] = []
        for index in 1...attempts {
            let observation = boundStrayMenuWitnessObservation(menuItem, runtime: runtime)
            labels.append(observation.diagnosticLabel)
            Log.info("modal_menu_witness poll=\(index) status=\(observation.diagnosticLabel)", subsystem: .ax)
            if observation == .gone { break }
            if index < attempts {
                try? await Task.sleep(nanoseconds: observationDelayNanoseconds)
            }
        }
        return ModalReconcileWitnessSummary(labels: labels)
    }

    /// A button's visible label — `AXTitle` first (what AppleScript `button "X"`
    /// matches), falling back to `AXDescription` for buttons that only expose the
    /// description.
    private static func buttonLabel(_ button: AXUIElement, runtime: AXHelpers.Runtime) -> String {
        (AXHelpers.getTitle(button, runtime: runtime)
            ?? AXHelpers.getDescription(button, runtime: runtime)
            ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Executor

    private struct ModalActionPerformResult {
        let performed: Bool
        let actionAttempted: Bool
        let refusal: AlertAcknowledgeRefusal?
        let actionFailure: AXHelpers.AXActionError?
        let sheetWitness: [ModalSheetWitnessPoll]
        let witnessSummary: ModalReconcileWitnessSummary?
    }

    private static func perform(
        _ decision: ModalReconciliation.ModalReconcileDecision,
        alertTarget: AXLogicProElements.BlockingDialogTarget?,
        strayMenuTarget: AXUIElement?,
        sheet: AXUIElement?,
        mainWindow: ModalMainWindowLookup,
        createButton: AXUIElement?,
        createButtonTitle: String,
        deleteButton: AXUIElement?,
        deletePrimaryTitle: String,
        runtime: AXLogicProElements.Runtime,
        witnessAttempts: Int,
        witnessDelayNanoseconds: UInt64
    ) async -> ModalActionPerformResult {
        switch decision {
        case .noAction, .failClosed:
            return ModalActionPerformResult(
                performed: false, actionAttempted: false, refusal: nil, actionFailure: nil, sheetWitness: [], witnessSummary: nil
            )
        case .clickCreate:
            let action = clickNewTrackCreateButton(
                createButton: createButton,
                expectedTitle: createButtonTitle,
                runtime: runtime
            )
            // A description-only New Track classification may precede the
            // Create control's appearance. There was no direct action to
            // witness yet, so return immediately and let the caller's bounded
            // outer poll read the same modal again rather than spending a full
            // sheet-witness budget on a no-op.
            guard action.attempted else {
                return ModalActionPerformResult(
                    performed: false,
                    actionAttempted: false,
                    refusal: nil,
                    actionFailure: nil,
                    sheetWitness: [],
                    witnessSummary: nil
                )
            }
            let witness: [ModalSheetWitnessPoll]
            if let sheet {
                witness = await pollBoundSheetWitness(
                    sheet,
                    runtime: runtime,
                    observationAttempts: witnessAttempts,
                    observationDelayNanoseconds: witnessDelayNanoseconds
                )
            } else {
                witness = []
            }
            var summary = ModalReconcileWitnessSummary(sheetWitness: witness)
            let completeBlockerSetIsClear = completeModalReadIsClear(
                runtime: runtime, mainWindow: mainWindow
            )
            summary = summary.withBlockerSetClear(completeBlockerSetIsClear)
            Log.info(
                "modal_sheet_confirmation action=click_create accepted=\(action.accepted) "
                    + "bound_sheet_gone=\(summary.observedGone) blocker_set_clear=\(completeBlockerSetIsClear)",
                subsystem: .ax
            )
            return ModalActionPerformResult(
                // AX accepts a press before Logic applies it. A subsequently
                // invalid sheet identity only says that this sheet disappeared;
                // it cannot distinguish our press from the user closing it.
                // Keep the direct action and bound observations in the receipt,
                // but never turn that temporal correlation into a causal claim.
                performed: false,
                actionAttempted: action.attempted,
                refusal: nil,
                actionFailure: action.failure,
                sheetWitness: witness,
                witnessSummary: summary
            )
        case .confirmDelete:
            let action = confirmDeleteTracksSheet(
                deleteButton: deleteButton,
                expectedTitle: deletePrimaryTitle,
                runtime: runtime
            )
            let witness: [ModalSheetWitnessPoll]
            if let sheet {
                witness = await pollBoundSheetWitness(
                    sheet,
                    runtime: runtime,
                    observationAttempts: witnessAttempts,
                    observationDelayNanoseconds: witnessDelayNanoseconds
                )
            } else {
                witness = []
            }
            var summary = ModalReconcileWitnessSummary(sheetWitness: witness)
            let completeBlockerSetIsClear = completeModalReadIsClear(
                runtime: runtime, mainWindow: mainWindow
            )
            summary = summary.withBlockerSetClear(completeBlockerSetIsClear)
            Log.info(
                "modal_sheet_confirmation action=confirm_delete accepted=\(action.accepted) "
                    + "bound_sheet_gone=\(summary.observedGone) blocker_set_clear=\(completeBlockerSetIsClear)",
                subsystem: .ax
            )
            return ModalActionPerformResult(
                // See clickCreate above: the observations establish only that
                // the captured sheet is gone, not what caused the close.
                performed: false,
                actionAttempted: action.attempted,
                refusal: nil,
                actionFailure: action.failure,
                sheetWitness: witness,
                witnessSummary: summary
            )
        case .acknowledgeAlert:
            let result = acknowledgeTopLevelAlert(target: alertTarget, runtime: runtime)
            var summary = await pollBoundTopLevelAlertWitness(
                alertTarget?.element,
                runtime: runtime,
                observationAttempts: witnessAttempts,
                observationDelayNanoseconds: witnessDelayNanoseconds
            )
            let completeBlockerSetIsClear = completeModalReadIsClear(
                runtime: runtime, mainWindow: mainWindow
            )
            summary = summary.withBlockerSetClear(completeBlockerSetIsClear)
            return ModalActionPerformResult(
                // A direct press and a later disappearance are not proof that
                // our press closed this alert. The bound identity and complete
                // blocker-set observations are retained in the receipt instead.
                performed: false,
                actionAttempted: result.attempted,
                refusal: result.refusal,
                actionFailure: result.actionFailure,
                sheetWitness: [],
                witnessSummary: summary
            )
        case .escapeMenu:
            let actionAccepted = cancelMenu(of: strayMenuTarget, runtime: runtime)
            var summary = await pollBoundStrayMenuWitness(
                strayMenuTarget,
                runtime: runtime,
                observationAttempts: witnessAttempts,
                observationDelayNanoseconds: witnessDelayNanoseconds
            )
            let completeBlockerSetIsClear = completeModalReadIsClear(
                runtime: runtime, mainWindow: mainWindow
            )
            summary = summary.withBlockerSetClear(completeBlockerSetIsClear)
            Log.info(
                "modal_menu_confirmation menu_cancelled=\(actionAccepted) "
                    + "bound_menu_gone=\(summary.observedGone) blocker_set_clear=\(completeBlockerSetIsClear)",
                subsystem: .ax
            )
            return ModalActionPerformResult(
                // A menu may close for another reason before its bound target is polled, so the
                // witness reports what it saw and nothing is claimed as performed.
                performed: false,
                actionAttempted: actionAccepted,
                refusal: nil,
                actionFailure: nil,
                sheetWitness: [],
                witnessSummary: summary
            )
        }
    }

    /// Re-read the complete blocker set against the exact sheet host that the
    /// action targeted. `AXMainWindow` can drift while a sheet is closing, so a
    /// fresh main-window lookup could inspect an auxiliary window and miss a
    /// replacement sheet still attached to the arrange window.
    static func freshCompleteModalReadIsClear(
        in sheetHost: AXUIElement?,
        runtime: AXLogicProElements.Runtime
    ) -> Bool {
        guard let sheetHost else { return false }
        return completeModalReadIsClear(runtime: runtime, mainWindow: .found(sheetHost))
    }

    private static func completeModalReadIsClear(
        runtime: AXLogicProElements.Runtime,
        mainWindow: ModalMainWindowLookup
    ) -> Bool {
        let read = readModalSignalsAndAlertTarget(
            runtime: runtime,
            mainWindow: mainWindow
        )
        return ModalReconciliation.classify(read.signals) == .none
            && read.modalObservationIsComplete
    }

    /// Press the mandatory New Track sheet's resolved `Create` / `생성` element.
    /// Escape/Cancel are inert on this sheet; an unavailable or rejected element
    /// is reported by the false action result and is never replaced by a fresh
    /// ordinal lookup.
    ///
    /// `expectedTitle` re-binds the label immediately before pressing, the same
    /// discipline `acknowledgeTopLevelAlert` already applies to its target: the
    /// AX identity captured at classification time can still resolve while
    /// Logic has repurposed the control underneath it. A changed label means
    /// this is no longer the control that was classified, so this refuses to
    /// press it blind — the caller's bounded outer poll re-reads and
    /// re-classifies instead.
    private static func clickNewTrackCreateButton(
        createButton: AXUIElement?,
        expectedTitle: String,
        runtime: AXLogicProElements.Runtime
    ) -> (attempted: Bool, accepted: Bool, failure: AXHelpers.AXActionError?) {
        guard let createButton else { return (false, false, nil) }
        guard buttonLabel(createButton, runtime: runtime.ax) == expectedTitle else {
            return (false, false, nil)
        }
        switch AXHelpers.performActionResult(createButton, kAXPressAction as String, runtime: runtime.ax) {
        case .success:
            return (true, true, nil)
        case .failure(let error):
            return (true, false, error)
        }
    }

    /// Confirm the delete-channel-strips sheet by pressing its resolved primary
    /// destructive button. A missing or rejected element is an unperformed
    /// action, not permission to send Return at an unidentified sheet.
    ///
    /// `expectedTitle` re-binds the label immediately before pressing — see
    /// `clickNewTrackCreateButton`. This destructive press is exactly where a
    /// stale identity matters most: a control whose label changed since
    /// classification is refused rather than pressed on the strength of an AX
    /// identity alone.
    private static func confirmDeleteTracksSheet(
        deleteButton: AXUIElement?,
        expectedTitle: String,
        runtime: AXLogicProElements.Runtime
    ) -> (attempted: Bool, accepted: Bool, failure: AXHelpers.AXActionError?) {
        guard let deleteButton else { return (false, false, nil) }
        guard buttonLabel(deleteButton, runtime: runtime.ax) == expectedTitle else {
            return (false, false, nil)
        }
        switch AXHelpers.performActionResult(deleteButton, kAXPressAction as String, runtime: runtime.ax) {
        case .success:
            return (true, true, nil)
        case .failure(let error):
            return (true, false, error)
        }
    }

    /// Acknowledge a single-button top-level informational alert.
    ///
    /// #453: the classifier gates this to EXACTLY ONE titled button — two or more
    /// means a choice, and choices are never auto-answered. That decision used to
    /// be made once and then thrown away: the executor re-resolved `first window
    /// whose subrole is "AXDialog"` in AppleScript and clicked, so a dialog that
    /// arrived in between was clicked though it was never classified, and a failed
    /// title lookup fell through to `click button 1` with no count check at all.
    /// On that fallback the safety discriminator did not participate.
    ///
    /// The gate is now enforced where the click happens, and three things changed
    /// to make that possible:
    ///
    /// - The dialog is the ELEMENT the classifier read, carried here directly. No
    ///   predicate is evaluated a second time, so there is no window in which a
    ///   different dialog can be substituted.
    /// - The button set is re-read from that element immediately before pressing
    ///   and must still be exactly one. A dialog that gained a button between
    ///   classification and click is refused.
    /// - The first-button fallback is gone. There is no path that presses a
    ///   control the single-button rule did not authorize.
    ///
    /// Refusal is the safe direction: an unacknowledged alert leaves the operator
    /// with a visible dialog, while a wrong click answers a question on their
    /// behalf and cannot be undone.
    private static func acknowledgeTopLevelAlert(
        target: AXLogicProElements.BlockingDialogTarget?,
        runtime: AXLogicProElements.Runtime
    ) -> (attempted: Bool, pressed: Bool, refusal: AlertAcknowledgeRefusal?, actionFailure: AXHelpers.AXActionError?) {
        guard let target else { return (false, false, .targetUnavailable, nil) }

        // Re-read the complete AXModal-gated top-level set and require the
        // currently actionable alert to be the SAME element. The older generic
        // dialog helper identifies by subrole only, which would let a window
        // that stopped vending `AXModal == true` reach a press. This is what
        // makes replacement, loss of modality, and several dialogs refusals
        // rather than silent mis-clicks.
        let current: AXLogicProElements.BlockingDialogTarget
        switch topLevelDialogRead(runtime: runtime) {
        case .informational(let observed):
            current = observed
        case .none:
            return (false, false, .targetGone, nil)
        case .mandatoryNewTrack, .deleteConfirm, .blocking, .unreadable(_):
            // A delete-confirm dialog is not an informational alert and must never be acknowledged by
            // this path: acknowledging means pressing the single button, and this dialog's buttons are a
            // CHOICE. Grouped with the other non-informational outcomes so the alert acknowledger
            // refuses rather than guessing.
            return (false, false, .targetChanged, nil)
        }
        guard CFEqual(current.element, target.element) else {
            return (false, false, .targetChanged, nil)
        }

        guard target.buttons.count == 1, let classifiedButton = target.buttons.first else {
            return (false, false, .targetChanged, nil)
        }

        // Re-read the count from the live element rather than trusting the count
        // captured at classification time. The element *and* title must still
        // be the button that the classifier published: a one-button dialog can
        // turn its harmless "OK" into a destructive "Don't Save" without
        // changing its count.
        let buttons: [(element: AXUIElement, title: String)]
        switch AXLogicProElements.titledButtonsRead(of: current.element, runtime: runtime.ax) {
        case .unreadable:
            return (false, false, .buttonCountChanged, nil)
        case .buttons(let observed):
            buttons = observed
        }
        guard buttons.count == 1, let only = buttons.first else {
            return (false, false, .buttonCountChanged, nil)
        }
        guard CFEqual(only.element, classifiedButton.element), only.title == classifiedButton.title else {
            return (false, false, .targetChanged, nil)
        }

        switch AXHelpers.performActionResult(classifiedButton.element, kAXPressAction as String, runtime: runtime.ax) {
        case .success:
            return (true, true, nil, nil)
        case .failure(let error):
            return (true, false, .pressFailed, error)
        }
    }

    /// Closes the open menu of this menu-bar item by AXCancel on the menu itself; true when there was one to
    /// cancel. Not Escape: a key goes to whatever holds the keyboard, and with a system question open that is
    /// the question. Measured on Logic 13.0: AXCancel closed the Edit menu, and the item read unselected.
    ///
    /// Never AXCancel on the title: it answers 0, and Logic stayed in the menu's own event loop until it was
    /// restarted, answering no AppleScript and no other program (LB-155).
    static func cancelMenu(of item: AXUIElement?, runtime: AXLogicProElements.Runtime) -> Bool {
        AXHelpers.$cleanupDeadline.withValue(AXHelpers.cleanupLimit()) {
            guard let item, let menu = AXHelpers.findChild(of: item, role: kAXMenuRole, runtime: runtime.ax) else { return false }
            _ = AXHelpers.performAction(menu, kAXCancelAction as String, runtime: runtime.ax)
            return true
        }
    }

    /// Whether the menu of this menu-bar item is gone: the title reads unselected and its AXMenu has no size.
    /// Measured on Logic 13.0 (View and Edit): 0 by 0 while closed, 313 by 436 and 332 by 807 while open. An
    /// unselected title alone does not say so (LB-155).
    static func menuIsGone(of item: AXUIElement, runtime: AXLogicProElements.Runtime) -> Bool {
        guard AXHelpers.getAttribute(item, kAXSelectedAttribute as String, runtime: runtime.ax) as Bool? == false else { return false }
        let menu = AXHelpers.getChildren(item, runtime: runtime.ax)
            .first { AXHelpers.getRole($0, runtime: runtime.ax) == kAXMenuRole as String }
        return menu.flatMap { AXHelpers.getSize($0, runtime: runtime.ax) }.map { $0.width == 0 || $0.height == 0 } ?? true
    }

    /// Whether the menu of this menu-bar item shows as open. Not the opposite of `menuIsGone`: what does not
    /// read is neither.
    static func menuIsShown(of item: AXUIElement, runtime: AXLogicProElements.Runtime) -> Bool {
        AXHelpers.getAttribute(item, kAXSelectedAttribute as String, runtime: runtime.ax) as Bool? == true
    }

    /// Cancels the open menu of this menu-bar item and reads for at most a second whether it is gone. After
    /// false the caller opens no menu and sends no key any more; it answers that the menu is open.
    static func closeMenu(of item: AXUIElement, runtime: AXLogicProElements.Runtime) async -> Bool {
        await AXHelpers.$cleanupDeadline.withValue(AXHelpers.cleanupLimit()) {
            if !cancelMenu(of: item, runtime: runtime) { return !AXHelpers.walkStopped && menuIsGone(of: item, runtime: runtime) }
            return await waitForEffect(1) { menuIsGone(of: item, runtime: runtime) }
        }
    }

    // MARK: - Owned New Track sheet cleanup (#883)

    /// What a give-up path did about the New Track sheet its own operation raised, and what a
    /// fresh read saw afterwards. `observedClosed` is a re-read, never an inference from the press.
    struct NewTrackSheetCleanup: Sendable, Equatable {
        /// Why no dismissal was issued. Each names the gate that stopped it, not a guess about
        /// what is on screen.
        enum Refusal: String, Sendable, Equatable {
            case modalReadIncomplete = "modal_read_incomplete"
            /// A sheet is up, but it does not classify as New Track, so this operation cannot
            /// attribute it to itself.
            case notNewTrackSheet = "not_new_track_sheet"
            case cancelNotIdentified = "cancel_not_identified"
            case cancelDisabled = "cancel_disabled"
            case cancelLabelChanged = "cancel_label_changed"
        }

        let dismissAttempted: Bool
        let refusal: Refusal?
        let actionFailure: AXHelpers.AXActionError?
        /// The pressed sheet's own AX identity read back `invalidUIElement`. Meaningful only when
        /// a dismissal was attempted.
        let boundSheetGone: Bool
        let observedClosed: Bool
        let postCleanupKind: ModalReconciliation.BlockingModalKind
        let postCleanupObservationComplete: Bool
        let pollCount: Int

        var envelopeValue: [String: Any] {
            var value: [String: Any] = [
                "result": observedClosed ? "observed_closed" : "not_observed_closed",
                "dismiss_attempted": dismissAttempted,
                "post_cleanup_modal": AccessibilityChannel.reconcileKindLabel(postCleanupKind),
                "post_cleanup_observation": postCleanupObservationComplete ? "complete" : "incomplete",
                "polls": pollCount,
            ]
            if dismissAttempted {
                value["method"] = "cancel_button"
                value["bound_sheet_gone"] = boundSheetGone
            }
            if let refusal {
                value["refusal"] = refusal.rawValue
            }
            if let actionFailure {
                value["action_error"] = actionFailure.diagnosticLabel
            }
            return value
        }
    }

    /// A sheet-shaped blocker is still up. The New Track sheet counts as closed only when a
    /// complete read finds none of these: a New Track sheet whose labels drifted can classify
    /// as `unknownSheet`, and reading that as closed would claim a close nobody saw.
    static func kindIsSheetShaped(_ kind: ModalReconciliation.BlockingModalKind) -> Bool {
        switch kind {
        case .mandatoryNewTrack, .unknownSheet, .deleteConfirm:
            return true
        case .none, .informationalAlert, .strayMenu:
            return false
        }
    }

    /// Dismiss the New Track sheet an operation raised and then gave up on, and re-read whether
    /// it closed.
    ///
    /// The CALLER owns attribution: it calls this only for a sheet its own action raised
    /// (`project.new`'s mandatory sheet, or the one a `track.create_*` menu press opened). This
    /// function adds the second half of that gate: it re-reads, and acts only on a sheet that
    /// still classifies as `.mandatoryNewTrack` — never on an unknown sheet, a delete
    /// confirmation or an alert.
    ///
    /// The dismissal is the sheet's own Cancel, resolved by `AXLocalePolicy.cancelButton` in the
    /// same reader pass that looks for Create, re-bound by label immediately before the press
    /// the way `clickNewTrackCreateButton` re-binds Create. That is the mechanism the Save As and
    /// Go To Position cleanups already use; no Escape is sent, because a key goes to whatever
    /// window has focus and cannot be bound to this sheet. A Cancel that reads disabled is not
    /// pressed.
    static func dismissOwnedNewTrackSheet(
        runtime: AXLogicProElements.Runtime = .production,
        observationAttempts: Int = 10,
        observationDelayNanoseconds: UInt64 = 100_000_000
    ) async -> NewTrackSheetCleanup {
        await AXHelpers.$cleanupDeadline.withValue(AXHelpers.cleanupLimit()) {
            await dismissOwnedNewTrackSheetCleanup(runtime: runtime, observationAttempts: observationAttempts, observationDelayNanoseconds: observationDelayNanoseconds)
        }
    }

    static func dismissOwnedNewTrackSheetCleanup(
        runtime: AXLogicProElements.Runtime = .production,
        observationAttempts: Int = 10,
        observationDelayNanoseconds: UInt64 = 100_000_000
    ) async -> NewTrackSheetCleanup {
        let read = readModalSignalsAndAlertTarget(runtime: runtime)
        let kind = ModalReconciliation.classify(read.signals)

        func unattempted(_ refusal: NewTrackSheetCleanup.Refusal?) -> NewTrackSheetCleanup {
            NewTrackSheetCleanup(
                dismissAttempted: false,
                refusal: refusal,
                actionFailure: nil,
                boundSheetGone: false,
                observedClosed: refusal == nil
                    && read.modalObservationIsComplete
                    && !kindIsSheetShaped(kind),
                postCleanupKind: kind,
                postCleanupObservationComplete: read.modalObservationIsComplete,
                pollCount: 1
            )
        }

        guard kind == .mandatoryNewTrack, let sheet = read.sheet else {
            if kindIsSheetShaped(kind) { return unattempted(.notNewTrackSheet) }
            if !read.modalObservationIsComplete { return unattempted(.modalReadIncomplete) }
            // The sheet is already gone on a complete read; there is nothing to dismiss.
            return unattempted(nil)
        }
        guard let cancel = read.cancelButton else { return unattempted(.cancelNotIdentified) }
        if (AXHelpers.getAttribute(cancel, kAXEnabledAttribute as String, runtime: runtime.ax) as Bool?) == false {
            return unattempted(.cancelDisabled)
        }
        guard buttonLabel(cancel, runtime: runtime.ax) == read.signals.cancelButtonTitle else {
            return unattempted(.cancelLabelChanged)
        }

        let actionFailure: AXHelpers.AXActionError?
        switch AXHelpers.performActionResult(cancel, kAXPressAction as String, runtime: runtime.ax) {
        case .success:
            actionFailure = nil
        case .failure(let error):
            actionFailure = error
        }

        // Two facts, as in `observeProjectCreationOutcome`: the pressed sheet's identity is gone,
        // AND a fresh complete read finds no sheet-shaped blocker. Either alone is not a close.
        // The main window is looked up again on every poll: on `project.new`'s mandatory sheet,
        // Cancel closes the untitled project itself (measured 2026-09-26: AXMainWindow read -25212
        // with no windows, then the project chooser became main). Reading the window captured
        // before the press walked a destroyed element and made every post-cleanup read incomplete.
        let attempts = max(1, observationAttempts)
        var boundSheetGone = false
        var postKind = kind
        var postComplete = false
        var polls = 0
        for index in 1...attempts {
            polls = index
            if boundSheetWitnessObservation(sheet, runtime: runtime) == .gone {
                boundSheetGone = true
            }
            let fresh = readModalSignalsAndAlertTarget(runtime: runtime)
            postKind = ModalReconciliation.classify(fresh.signals)
            postComplete = fresh.modalObservationIsComplete
            if boundSheetGone, postComplete, !kindIsSheetShaped(postKind) { break }
            if index < attempts {
                try? await Task.sleep(nanoseconds: observationDelayNanoseconds)
            }
        }
        let observedClosed = boundSheetGone && postComplete && !kindIsSheetShaped(postKind)
        Log.info(
            "new_track_sheet_cleanup press_error=\(actionFailure?.diagnosticLabel ?? "none") "
                + "bound_sheet_gone=\(boundSheetGone) observed_closed=\(observedClosed)",
            subsystem: .ax
        )
        return NewTrackSheetCleanup(
            dismissAttempted: true,
            refusal: nil,
            actionFailure: actionFailure,
            boundSheetGone: boundSheetGone,
            observedClosed: observedClosed,
            postCleanupKind: postKind,
            postCleanupObservationComplete: postComplete,
            pollCount: polls
        )
    }

    // MARK: - Extras labels

    /// Stable wire label for the reconciled modal kind (merged into op extras).
    static func reconcileKindLabel(_ kind: ModalReconciliation.BlockingModalKind) -> String {
        switch kind {
        case .none: return "none"
        case .mandatoryNewTrack: return "mandatory_new_track"
        case .deleteConfirm: return "delete_confirm"
        case .informationalAlert: return "informational_alert"
        case .strayMenu: return "stray_menu"
        case .unknownSheet: return "unknown_sheet"
        }
    }

    /// Stable wire label for the reconciliation action taken (merged into extras).
    static func reconcileActionLabel(_ decision: ModalReconciliation.ModalReconcileDecision) -> String {
        switch decision {
        case .noAction: return "none"
        case .clickCreate: return "click_create"
        case .confirmDelete: return "confirm_delete"
        case .acknowledgeAlert: return "acknowledge_alert"
        case .escapeMenu: return "cancel_menu"
        case .failClosed: return "fail_closed"
        }
    }

    /// A reconciliation decision names a permitted action, not an action that
    /// occurred. Response envelopes may carry that label only after the bound
    /// executor actually issued its direct press/key event.
    static func attemptedReconcileActionLabel(_ outcome: ModalReconcileOutcome) -> String {
        outcome.actionAttempted ? reconcileActionLabel(outcome.decision) : "none"
    }

    /// Merge reconciliation provenance into an op's extras — only when a modal
    /// was actually observed or the no-modal pass was incomplete, so the common
    /// complete no-sheet path stays noise-free.
    /// `new_track_dialog_auto_confirmed` is present only when the mandatory New
    /// Track sheet's "Create" was auto-clicked.
    static func mergeReconcileExtras(
        _ extras: inout [String: Any],
        kind: ModalReconciliation.BlockingModalKind,
        action: String,
        newTrackAutoConfirmed: Bool,
        witnessSummary: ModalReconcileWitnessSummary? = nil,
        refusal: AlertAcknowledgeRefusal? = nil,
        actionFailure: AXHelpers.AXActionError? = nil,
        unreadableReason: ModalReadFailure? = nil,
        sheetScanFailureDetail: ModalSheetScanFailureDetail? = nil
    ) {
        guard kind != .none || unreadableReason != nil else { return }
        if kind != .none {
            extras["reconciled_modal_kind"] = reconcileKindLabel(kind)
            extras["reconciled_action"] = action
            if newTrackAutoConfirmed {
                extras["new_track_dialog_auto_confirmed"] = true
            }
        } else {
            // Do not serialize a partial no-modal scan as either certified
            // `none` or a discovered `unknown_sheet`.
            extras["reconciled_modal_observation"] = "incomplete"
        }
        if let witnessSummary {
            // Per-poll traces are deliberately debug-log-only. Responses retain
            // a compact count summary so callers can see whether the effect was
            // observed without receiving a 30-entry diagnostic array.
            extras["modal_reconciliation_witness"] = witnessSummary.envelopeValue
        }
        // #453: an authorized action the executor declined. Reported so a caller
        // can tell "we chose not to act" from "we tried and refused"; the value is
        // a fixed structural token, never dialog text or a button title.
        if let refusal {
            extras["reconcile_refused"] = refusal.rawValue
        }
        if let actionFailure {
            // AX statuses are structural diagnostics (for example, -25202 for
            // a stale element), not an assertion about whether another actor
            // subsequently closed the modal.
            extras["reconcile_action_error"] = actionFailure.diagnosticLabel
        }
        if let unreadableReason {
            // The classifier kind alone does not explain whether a discovered
            // blocker was unknown or a no-modal observation was incomplete.
            // This fixed diagnostic provenance carries that distinction.
            unreadableReason.apply(to: &extras)
        }
        // #549: which exact node/scan/attribute the sheet scan gave up on,
        // ADDITIVE beside the existing status-only fields above.
        //
        // The `else if` is the load-bearing half. "The detail is threaded through every site that sets
        // `unreadableReason`" is a claim about coverage, and coverage claims decay: the next site added
        // will set the reason and forget the detail, and the field will simply be absent. An absent
        // field reads as "the scan had no unreadable node" — which is precisely the silence this field
        // exists to end. So a sheet-scan failure with no detail says so, loudly, instead of vanishing.
        // The write is TOTAL — every branch either sets the key or removes it. `verifyTrackCreation`
        // merges twice into one dictionary (`+Tracks.swift`: the post-menu outcome, then `var merged =
        // extras` and the final poll's outcome). Without the removal, a node recorded by the first merge
        // survives into a receipt whose reason came from the second: a `stray_menu_read_failed` envelope
        // carrying a node from a sheet scan in an earlier poll. That is the "names the wrong node
        // confidently" outcome this field exists to prevent, and it would be believed precisely because
        // the field looks specific.
        // The node moves with the reason it describes — both are written here, or neither is touched.
        //
        // The first version of this fix removed the key whenever THIS merge carried no detail, which was
        // wrong in the same shape it was fixing. The reason above is only written when this merge has
        // one, so a merge with no reason leaves the previous merge's reason standing; deleting its node
        // there strands a reason whose node was known and discarded. Scoping both to the same condition
        // keeps the pair consistent whichever merge last supplied it.
        if let unreadableReason {
            if let sheetScanFailureDetail {
                extras["reconciled_modal_unreadable_node"] = sheetScanFailureDetail.envelopeValue
            } else if unreadableReason.originatesInSheetScan {
                extras["reconciled_modal_unreadable_node"] = ModalSheetScanFailureDetail.unrecordedEnvelopeValue
            } else {
                extras.removeValue(forKey: "reconciled_modal_unreadable_node")
            }
        }
    }

    // MARK: - #1696 client dialog scan

    /// Every modal a client could be asked to decide (#1696), from ONE `AXWindows` read: for each
    /// window, its sheet (the reconciler's `firstSheetLookup`) and, when the window itself is
    /// AXModal, the window (with `topLevelDialogRead`'s help-tag and non-blocking-dialog
    /// exclusions). Reading the list once means a modal and a sheet seen in two different lists
    /// can never both be missed during a transition. Any unreadable entry makes the scan
    /// unreadable rather than partial.
    struct ClientDialogCandidate {
        let element: AXUIElement
        /// The window the sheet hangs on, or the modal window itself.
        let host: AXUIElement
        let isSheet: Bool
    }

    enum ClientDialogScan {
        case complete([ClientDialogCandidate])
        case unreadable(ModalReadFailure)

        /// The dialog a client is shown: a sheet first, as the reconciler classifies.
        var current: ClientDialogCandidate? {
            guard case .complete(let all) = self else { return nil }
            return all.first(where: \.isSheet) ?? all.first
        }
    }

    static func clientDialogScan(runtime: AXLogicProElements.Runtime) -> ClientDialogScan {
        guard let app = AXLogicProElements.appRoot(runtime: runtime) else {
            return .unreadable(.appRootUnavailable)
        }
        let windows: [AXUIElement]
        switch AXHelpers.getAXUIElementArrayRead(app, kAXWindowsAttribute as String, runtime: runtime.ax) {
        case .success(.elements(let observed)):
            windows = observed
        case .success(.absent), .success(.malformed):
            return .unreadable(.axWindowsPayloadUninterpretable)
        case .failure(let error):
            return .unreadable(.axWindowsReadFailed(error))
        }
        var found: [ClientDialogCandidate] = []
        for window in windows {
            let modal: Bool
            switch AXHelpers.getAttributeResult(
                window, kAXModalAttribute as String, runtime: runtime.ax
            ) as Result<Bool?, AXHelpers.AXStatusError> {
            case .success(.some(false)):
                modal = false
            case .success(.some(true)):
                if windowRoleReadsAsHelpTag(window, runtime: runtime.ax) { continue }
                modal = true
            case .success(.none):
                if windowRoleReadsAsHelpTag(window, runtime: runtime.ax) { continue }
                return .unreadable(.topLevelWindowModalReadFailed(.malformedAttribute))
            case .failure(let error):
                if windowRoleReadsAsHelpTag(window, runtime: runtime.ax) { continue }
                return .unreadable(.topLevelWindowModalReadFailed(error))
            }
            switch firstSheetLookup(in: window, maxDepth: 32, runtime: runtime.ax, site: .anyWindowSheetLookup) {
            case .found(let sheet):
                found.append(ClientDialogCandidate(element: sheet, host: window, isSheet: true))
            case .incomplete(let reason, _), .unreadable(let reason, _):
                return .unreadable(reason)
            case .absent:
                break
            }
            guard modal else { continue }
            // AXModal already proved this window blocks; a failed subrole read only means the
            // dialog-only exclusions below cannot clear it.
            let subrole: String?
            switch AXHelpers.getAttributeResult(
                window, kAXSubroleAttribute as String, runtime: runtime.ax
            ) as Result<String?, AXHelpers.AXStatusError> {
            case .success(let value): subrole = value
            case .failure: subrole = nil
            }
            guard AXLogicProElements.isBlockingModalWindow(
                window, observedSubrole: subrole, runtime: runtime.ax
            ) else { continue }
            found.append(ClientDialogCandidate(element: window, host: window, isSheet: false))
        }
        return .complete(found)
    }
}
