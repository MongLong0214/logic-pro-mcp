import ApplicationServices
import Foundation

/// The measured, deliberately small write surface for Logic's host-provided
/// Controls view. A parameter name belongs to its AXRow, not to the control:
/// this locator binds the row's AXStaticText label to exactly one control in
/// that row and never inherits AX traversal position.
///
/// Only AXCheckBox actuation is qualified. AXSlider's advertised settable
/// value/increment actions were measured on 2026-09-02 to be inert;
/// AXPopUpButton selection was measured on 2026-09-04: the menu opens, but it
/// exposes only the current choice or several identically-titled options, so no
/// choice can be named. Both roles are returned as
/// explicit refusals and are never actuated here.
enum ControlsViewBooleanParameterWriter {
    enum LocatorFailure: String, Error, Sendable, Equatable {
        case controlsViewTableNotFound
        case controlsViewTableAmbiguous
        case rowLabelMissing
        case rowLabelAmbiguous
        case rowLabelNotFound
        case rowStructureInvalid
        case controlMissing
        case controlAmbiguous
        case accessibilityReadFailed
        case accessibilityReadMalformed
        case checkboxNotFound
        case sliderNotActuable
        case popupNotAddressableByName
        case unsupportedControlRole

        var observation: String {
            switch self {
            case .controlsViewTableNotFound:
                return "no unique AXTable was available after selecting Controls view"
            case .controlsViewTableAmbiguous:
                return "more than one AXTable was available after selecting Controls view"
            case .rowLabelMissing:
                return "the Controls-view AXRow exposes no AXStaticText label inside an AXCell"
            case .rowLabelAmbiguous:
                return "the Controls-view AXRow exposes more than one AXStaticText label inside its cells"
            case .rowLabelNotFound:
                return "no Controls-view AXRow label matched the requested parameter"
            case .rowStructureInvalid:
                return "the labelled Controls-view AXRow did not expose one AXCell with its label and control as siblings"
            case .controlMissing:
                return "the labelled Controls-view AXRow exposes no candidate control"
            case .controlAmbiguous:
                return "the labelled Controls-view AXRow exposes several candidate controls; no control was chosen by position"
            case .accessibilityReadFailed:
                return "an AX role, child list, or label-value read failed while binding the Controls-view AXRow; no partially classified control was used"
            case .accessibilityReadMalformed:
                return "the Controls-view AXRows attribute returned a malformed payload; an undecodable row list is not evidence that the table is empty"
            case .checkboxNotFound:
                return "the labelled Controls-view AXRow did not resolve to an AXCheckBox"
            case .sliderNotActuable:
                return "Controls-view AXSlider actuation is refused: on 2026-09-02 direct AXValue set and AXIncrement both reported success but the measured slider did not change"
            case .popupNotAddressableByName:
                return "Controls-view AXPopUpButton actuation is refused: measured 2026-09-04, an opened menu exposes only the current choice or several identically-titled options, so no choice can be named and no menu action is guessed"
            case .unsupportedControlRole:
                return "the labelled Controls-view row resolved to an unsupported control role"
            }
        }
    }

    enum PluginWindowView: String, Sendable, Equatable {
        case controls
        case editor

        fileprivate var labels: AXLocalePolicy.LabelSet {
            switch self {
            case .controls:
                AXLocalePolicy.pluginWindowControlsViewMenuItem
            case .editor:
                AXLocalePolicy.pluginWindowEditorViewMenuItem
            }
        }
    }

    /// These reads select the AX element that will receive an action. A failed
    /// read therefore refuses instead of silently dropping a candidate and
    /// risking an action on a different element.
    enum ViewEvidenceReadFailure: Error, Sendable, Equatable {
        enum Source: Sendable, Equatable {
            case switcherCensus
            case switcherDescription
            case menuItemCensus
            case menuItemEnabled
            case sliderCensus
            case sliderDescription
        }

        case switcherCensus(AXHelpers.AXStatusError)
        case switcherDescription(AXHelpers.AXStatusError)
        case menuItemCensus(AXHelpers.AXStatusError)
        case menuItemEnabled(AXHelpers.AXStatusError)
        case sliderCensus(AXHelpers.AXStatusError)
        case sliderDescription(AXHelpers.AXStatusError)
        case invalidUIElementRereadExhausted(Source, attempts: Int)

        var observation: String {
            switch self {
            case let .switcherCensus(error):
                return "the plugin-window View-switcher census failed (AXChildren/AXRole status \(error.diagnosticLabel))"
            case let .switcherDescription(error):
                return "the plugin-window View-switcher AXDescription read failed (status \(error.diagnosticLabel))"
            case let .menuItemCensus(error):
                return "the scoped View-menu item census failed (AXChildren/AXRole/AXTitle/AXDescription status \(error.diagnosticLabel))"
            case let .menuItemEnabled(error):
                return "the scoped View-menu item's AXEnabled read failed (status \(error.diagnosticLabel))"
            case let .sliderCensus(error):
                return "the plugin-window AXSlider census failed (AXChildren/AXRole status \(error.diagnosticLabel))"
            case let .sliderDescription(error):
                return "a plugin-window AXSlider AXDescription read failed (status \(error.diagnosticLabel))"
            case let .invalidUIElementRereadExhausted(source, attempts):
                return "\(Self.observation(for: source, status: AXError.invalidUIElement.rawValue)) after \(attempts) attempts; the bound plugin window was re-resolved before each re-read"
            }
        }

        /// `kAXErrorInvalidUIElement` means Logic replaced part of this view's
        /// AX tree while its census was walking it (2026-09-03). The read says
        /// neither that a candidate is absent nor that the window is durably
        /// unreadable, so the honest response is to re-resolve the bound window
        /// and take the structural evidence again.
        var invalidUIElementSource: Source? {
            switch self {
            case let .switcherCensus(error) where error.raw == AXError.invalidUIElement.rawValue:
                return .switcherCensus
            case let .switcherDescription(error) where error.raw == AXError.invalidUIElement.rawValue:
                return .switcherDescription
            case let .menuItemCensus(error) where error.raw == AXError.invalidUIElement.rawValue:
                return .menuItemCensus
            case let .menuItemEnabled(error) where error.raw == AXError.invalidUIElement.rawValue:
                return .menuItemEnabled
            case let .sliderCensus(error) where error.raw == AXError.invalidUIElement.rawValue:
                return .sliderCensus
            case let .sliderDescription(error) where error.raw == AXError.invalidUIElement.rawValue:
                return .sliderDescription
            case .switcherCensus, .switcherDescription, .menuItemCensus, .menuItemEnabled,
                 .sliderCensus, .sliderDescription, .invalidUIElementRereadExhausted:
                return nil
            }
        }

        var invalidUIElementRereadAttempts: Int? {
            guard case let .invalidUIElementRereadExhausted(_, attempts) = self else {
                return nil
            }
            return attempts
        }

        private static func observation(for source: Source, status: Int32) -> String {
            switch source {
            case .switcherCensus:
                return "the plugin-window View-switcher census failed (AXChildren/AXRole status \(status))"
            case .switcherDescription:
                return "the plugin-window View-switcher AXDescription read failed (status \(status))"
            case .menuItemCensus:
                return "the scoped View-menu item census failed (AXChildren/AXRole/AXTitle/AXDescription status \(status))"
            case .menuItemEnabled:
                return "the scoped View-menu item's AXEnabled read failed (status \(status))"
            case .sliderCensus:
                return "the plugin-window AXSlider census failed (AXChildren/AXRole status \(status))"
            case .sliderDescription:
                return "a plugin-window AXSlider AXDescription read failed (status \(status))"
            }
        }
    }

    struct ViewStructureObservation: Sendable, Equatable {
        /// Counts are taken by a fresh classifier census at the structure
        /// deadline. `nil` means that exact count could not be read then; it is
        /// not a zero inferred from an unreadable AX subtree.
        let tableCount: Int?
        let rowCount: Int?
        let describedSliderCount: Int?
        let waitedMilliseconds: Int
    }

    enum ViewSwitchFailure: Error, Sendable, Equatable {
        case viewSwitcherNotFound
        case viewSwitcherAmbiguous
        case unmeasuredLocale
        case entryViewNotConfirmed
        case entryRowsUnreadable
        case viewEvidenceReadFailed(ViewEvidenceReadFailure)
        case viewMenuDidNotAppearBeforeDeadline
        case viewMenuReadFailed(AXHelpers.AXStatusError)
        case viewMenuAmbiguous
        case viewMenuItemNotFound(PluginWindowView)
        case viewMenuItemAmbiguous(PluginWindowView)
        case viewMenuItemDisabled(PluginWindowView)
        case contextOwnershipEnded
        case viewStructureDidNotConfirm(PluginWindowView, ViewStructureObservation)

        var observation: String {
            switch self {
            case .viewSwitcherNotFound:
                return "no plugin-window AXMenuButton was available to resolve the Controls view switcher"
            case .viewSwitcherAmbiguous:
                return "more than one AXMenuButton matched the measured View AXDescription"
            case .unmeasuredLocale:
                return "the plugin-window View AXDescription is not measured for this locale; no view name was guessed"
            case .entryRowsUnreadable:
                return "the single table in the bound window did not expose readable rows"
            case .entryViewNotConfirmed:
                return "the bound plugin window exposed neither a described native-editor AXSlider, an absent AXTable, nor one Controls-view AXTable with a label-and-sibling-control row; its entry view was not confirmed"
            case let .viewEvidenceReadFailed(error):
                return "view selection refused because \(error.observation); this is distinct from a missing switcher or menu item"
            case .viewMenuDidNotAppearBeforeDeadline:
                return "the measured View switcher exposed no scoped AXMenu before the menu-appearance deadline after AXPress"
            case let .viewMenuReadFailed(error):
                return "the measured View switcher's scoped AXMenu read failed after AXPress (AXChildren/AXRole status \(error.diagnosticLabel)); this is distinct from a menu-appearance deadline"
            case .viewMenuAmbiguous:
                return "the measured View switcher exposed several scoped AXMenus"
            case let .viewMenuItemNotFound(view):
                return "the scoped View menu exposed no measured \(view.labels.canonical) item"
            case let .viewMenuItemAmbiguous(view):
                return "the scoped View menu exposed several measured \(view.labels.canonical) items"
            case let .viewMenuItemDisabled(view):
                return "the scoped View menu's measured \(view.labels.canonical) item did not expose AXEnabled == true, so AXPick was refused"
            case .contextOwnershipEnded:
                return "the acquired target context ended before the next View-menu action"
            case let .viewStructureDidNotConfirm(expected, _):
                return "after selecting the measured \(expected.labels.canonical) item, the bound plugin window did not expose the expected \(expected.rawValue) structure before the confirmation deadline"
            }
        }

        /// Structured observations for a `plugin_view_not_confirmed` envelope.
        /// Keep the phase separate from the prose observation so an intermittent
        /// refusal can be grouped without parsing a user-facing sentence.
        var responseDiagnostics: [String: Any] {
            switch self {
            case .contextOwnershipEnded:
                return ["plugin_view_switch_phase": "context_ended"]
            case .viewMenuDidNotAppearBeforeDeadline:
                return ["plugin_view_switch_phase": "menu_never_appeared"]
            case .viewMenuAmbiguous:
                return ["plugin_view_switch_phase": "menu_ambiguous"]
            case .viewMenuItemNotFound:
                return ["plugin_view_switch_phase": "item_not_found"]
            case .viewMenuItemAmbiguous:
                return ["plugin_view_switch_phase": "item_ambiguous"]
            case .viewMenuItemDisabled:
                return ["plugin_view_switch_phase": "item_not_enabled"]
            case let .viewStructureDidNotConfirm(_, observed):
                return [
                    "plugin_view_switch_phase": "pick_performed_structure_never_confirmed",
                    "plugin_view_structure_table_count": observed.tableCount ?? NSNull(),
                    "plugin_view_structure_row_count": observed.rowCount ?? NSNull(),
                    "plugin_view_structure_described_slider_count": observed.describedSliderCount ?? NSNull(),
                    "plugin_view_structure_waited_ms": observed.waitedMilliseconds,
                ]
            case .viewSwitcherNotFound:
                return ["plugin_view_switch_phase": "switcher_not_found"]
            case .viewSwitcherAmbiguous:
                return ["plugin_view_switch_phase": "switcher_ambiguous"]
            case .unmeasuredLocale:
                return ["plugin_view_switch_phase": "switcher_locale_unmeasured"]
            case .entryViewNotConfirmed, .entryRowsUnreadable:
                return ["plugin_view_switch_phase": "entry_view_not_confirmed"]
            case let .viewEvidenceReadFailed(error):
                var diagnostics: [String: Any] = ["plugin_view_switch_phase": "view_evidence_read_failed"]
                if let attempts = error.invalidUIElementRereadAttempts {
                    diagnostics["plugin_view_evidence_read_attempts"] = attempts
                }
                return diagnostics
            case .viewMenuReadFailed:
                return ["plugin_view_switch_phase": "menu_read_failed"]
            }
        }

        fileprivate var invalidUIElementSource: ViewEvidenceReadFailure.Source? {
            guard case let .viewEvidenceReadFailed(error) = self else {
                return nil
            }
            return error.invalidUIElementSource
        }
    }

    enum LocatedControl {
        case checkBox(AXUIElement)
        case slider
        case popup
        case unsupported

        var failure: LocatorFailure? {
            switch self {
            case .checkBox:
                return nil
            case .slider:
                return .sliderNotActuable
            case .popup:
                return .popupNotAddressableByName
            case .unsupported:
                return .unsupportedControlRole
            }
        }
    }

    enum LocateResult {
        case found(LocatedControl)
        case refused(LocatorFailure)
    }

    enum ViewPreparationResult {
        case ready(ViewSession)
        case refused(ViewSwitchFailure, restoration: ViewRestoration?)
    }

    struct ViewRestoration: Sendable, Equatable {
        let attempted: Bool
        let confirmed: Bool
        let observedStructure: String?
        let entryView: PluginWindowView

        /// Only an observed structure different from the recorded entry view
        /// proves that the operation left the plug-in view changed. A failed
        /// restoration confirmation with no readable current view is unobserved,
        /// not evidence of a changed view.
        var leftViewChanged: Bool {
            observedStructure.map { $0 != entryView.rawValue } ?? false
        }
    }

    enum ViewPickBoundary: Sendable {
        case willPick
        case didPick
        case didObserveDuringConfirmation(AXUIElementSendable)
        case didConfirm(AXUIElementSendable)
    }

    /// Owns one confirmed temporary view selection. Its caller restores this
    /// exact entry view on every exit path, including a locator refusal.
    final class ViewSession: @unchecked Sendable {
        private let window: AXUIElement
        private let windowRefresher: () -> AXUIElement?
        private let entryView: PluginWindowView
        private let didSwitch: Bool
        private let menuAppearanceTimeout: TimeInterval
        private let headerBoundUndescribedView: ((PluginWindowView) -> Bool)?
        private let runtime: AXHelpers.Runtime
        private var restorationFinished = false

        fileprivate init(
            window: AXUIElement,
            windowRefresher: @escaping () -> AXUIElement?,
            entryView: PluginWindowView,
            didSwitch: Bool,
            menuAppearanceTimeout: TimeInterval,
            headerBoundUndescribedView: ((PluginWindowView) -> Bool)? = nil,
            runtime: AXHelpers.Runtime
        ) {
            self.window = window
            self.windowRefresher = windowRefresher
            self.entryView = entryView
            self.didSwitch = didSwitch
            self.menuAppearanceTimeout = menuAppearanceTimeout
            self.headerBoundUndescribedView = headerBoundUndescribedView
            self.runtime = runtime
        }

        /// Restoration is idempotent. Its observed outcome is serialized by the
        /// caller before it returns either a successful write or a State C; the
        /// already-observed parameter-write verdict is never recast as though it
        /// had not run.
        func restore(
            allowingChanges: () -> Bool = { true },
            observingPickBoundary: ((ViewPickBoundary) -> Void)? = nil
        ) -> ViewRestoration {
            guard !restorationFinished else {
                return ViewRestoration(
                    attempted: false,
                    confirmed: true,
                    observedStructure: nil,
                    entryView: entryView
                )
            }
            restorationFinished = true
            guard allowingChanges() else {
                return ViewRestoration(attempted: false, confirmed: false,
                    observedStructure: nil, entryView: entryView)
            }
            guard didSwitch else {
                return ViewRestoration(
                    attempted: false,
                    confirmed: true,
                    observedStructure: entryView.rawValue,
                    entryView: entryView
                )
            }
            switch switchView(
                to: entryView,
                in: window,
                windowRefresher: windowRefresher,
                menuAppearanceTimeout: menuAppearanceTimeout,
                confirmationTimeout: viewConfirmationTimeout,
                allowingChanges: allowingChanges,
                headerBoundUndescribedView: headerBoundUndescribedView,
                observingPickBoundary: observingPickBoundary,
                runtime: runtime
            ) {
            case let .confirmed(switched):
                return ViewRestoration(
                    attempted: switched,
                    confirmed: true,
                    observedStructure: entryView.rawValue,
                    entryView: entryView
                )
            case .refused:
                guard allowingChanges() else {
                    return ViewRestoration(attempted: true, confirmed: false,
                        observedStructure: nil, entryView: entryView)
                }
                let observed: PluginWindowView?
                if case let .success(.some(value)) = observedView(
                    in: window,
                    windowRefresher: windowRefresher,
                    headerBoundUndescribedView: headerBoundUndescribedView,
                    runtime: runtime
                ) {
                    observed = value
                } else {
                    observed = nil
                }
                return ViewRestoration(
                    attempted: true,
                    confirmed: observed == entryView,
                    observedStructure: observed?.rawValue,
                    entryView: entryView
                )
            }
        }
    }

    private enum ViewChangeResult {
        case confirmed(switched: Bool)
        case refused(ViewSwitchFailure, targetSelectionAttempted: Bool)
    }

    private enum ViewWaitResult {
        case confirmed(AXUIElementSendable)
        case deadlineExpired(ViewStructureObservation)
        case readFailed(ViewEvidenceReadFailure)
    }

    struct ToggleResult: Sendable, Equatable {
        let verified: Bool
        let pressAttempted: Bool
        let before: Bool?
        let observedAfterPress: Bool?
        let restoreAttempted: Bool
        let restoreObserved: Bool?
        let restoreObservedValue: Bool?
        let refusal: String?
    }

    /// Identify the entry view from the bound window's measured structure, then
    /// enter the requested view only when necessary. AXPress status and AXTitle
    /// are not confirmation: the requested structure must appear before the
    /// bounded confirmation deadline.
    /// A header-bound reader can supply a fresh occupied-instance witness for
    /// a view whose slider descriptions fail. It is renewed around the
    /// structural proof and retained for restoration. Default writers
    /// and callers without that witness retain description-failure refusal.
    static func prepareView(
        _ targetView: PluginWindowView,
        in window: AXUIElement,
        menuAppearanceTimeout: TimeInterval = viewMenuAppearanceTimeout,
        confirmationTimeout: TimeInterval = viewConfirmationTimeout,
        windowRefresher: (() -> AXUIElement?)? = nil,
        allowingChanges: () -> Bool = { true },
        headerBoundUndescribedView: ((PluginWindowView) -> Bool)? = nil,
        runtime: AXHelpers.Runtime = .production
    ) -> ViewPreparationResult {
        let effectiveWindowRefresher = windowRefresher ?? { window }
        let entryView: PluginWindowView
        // A window Logic has only just opened can expose its table before the
        // rows that make it Controls-shaped. That is an unsettled structure, not
        // a refusal: wait for it, bounded by the same deadline a view switch
        // gets, and refuse `entry_view_not_confirmed` only when it never settles.
        // Only a structure that was READ in full and is present-but-unconfirmed
        // is waited on: one table whose census and rows read without failure.
        // A failed census or row read is unreadable, not settling, and a
        // structural transition seen before any selection is not ours to wait
        // out (only an owned, post-selection transition is re-observed); both
        // refuse at once, and a view is never guessed.
        let entryDeadline = Date().addingTimeInterval(max(0, confirmationTimeout))
        var entryStructure = ControlsTableEvidence.unconfirmed
        var entryObservation = observedView(
            in: window,
            windowRefresher: effectiveWindowRefresher,
            headerBoundUndescribedView: headerBoundUndescribedView,
            observeTable: { entryStructure = $0 },
            runtime: runtime
        )
        while case .success(.none) = entryObservation, entryStructure == .settling {
            let remaining = entryDeadline.timeIntervalSinceNow
            guard remaining > 0 else { break }
            guard allowingChanges() else {
                return .refused(.contextOwnershipEnded, restoration: nil)
            }
            Thread.sleep(forTimeInterval: min(viewConfirmationPollInterval, remaining))
            entryStructure = .unconfirmed
            entryObservation = observedView(
                in: window,
                windowRefresher: effectiveWindowRefresher,
                headerBoundUndescribedView: headerBoundUndescribedView,
                observeTable: { entryStructure = $0 },
                runtime: runtime
            )
        }
        switch entryObservation {
        case let .success(.some(observed)):
            entryView = observed
        case .success(.none):
            if entryStructure == .rowsUnreadable, headerBoundUndescribedView != nil {
                return .refused(.entryRowsUnreadable, restoration: nil)
            }
            return .refused(.entryViewNotConfirmed, restoration: nil)
        case let .failure(error):
            return .refused(.viewEvidenceReadFailed(error), restoration: nil)
        }

        // A view already confirmed by its own positive evidence needs no
        // switcher read: no switcher will be acted on and there is no view to
        // restore. No further classifier read is needed once the requested
        // view was positively observed.
        guard entryView != targetView else {
            return .ready(ViewSession(
                window: window,
                windowRefresher: effectiveWindowRefresher,
                entryView: entryView,
                didSwitch: false,
                menuAppearanceTimeout: menuAppearanceTimeout,
                headerBoundUndescribedView: headerBoundUndescribedView,
                runtime: runtime
            ))
        }

        switch switchView(
            to: targetView,
            in: window,
            windowRefresher: effectiveWindowRefresher,
            menuAppearanceTimeout: menuAppearanceTimeout,
            confirmationTimeout: confirmationTimeout,
            allowingChanges: allowingChanges,
            headerBoundUndescribedView: headerBoundUndescribedView,
            runtime: runtime
        ) {
        case let .confirmed(switched):
            return .ready(ViewSession(
                window: window,
                windowRefresher: effectiveWindowRefresher,
                entryView: entryView,
                didSwitch: switched,
                menuAppearanceTimeout: menuAppearanceTimeout,
                headerBoundUndescribedView: headerBoundUndescribedView,
                runtime: runtime
            ))
        case let .refused(failure, targetSelectionAttempted):
            // A pressed menu item can have changed the view even when the
            // target structure did not settle before its deadline. Re-select
            // the entry view best-effort before refusing, so failed selection
            // paths do not strand it.
            let restoration: ViewRestoration?
            if targetSelectionAttempted && !allowingChanges() {
                restoration = ViewRestoration(attempted: false, confirmed: false,
                    observedStructure: nil, entryView: entryView)
            } else if targetSelectionAttempted {
                switch switchView(
                    to: entryView,
                    in: window,
                    windowRefresher: effectiveWindowRefresher,
                    menuAppearanceTimeout: menuAppearanceTimeout,
                    confirmationTimeout: confirmationTimeout,
                    forceSelection: true,
                    allowingChanges: allowingChanges,
                    headerBoundUndescribedView: headerBoundUndescribedView,
                    runtime: runtime
                ) {
                case let .confirmed(switched):
                    restoration = ViewRestoration(
                        attempted: switched,
                        confirmed: true,
                        observedStructure: entryView.rawValue,
                        entryView: entryView
                    )
                case .refused:
                    let observed: PluginWindowView?
                    if case let .success(.some(value)) = observedView(
                        in: window,
                        windowRefresher: effectiveWindowRefresher,
                        headerBoundUndescribedView: headerBoundUndescribedView,
                        runtime: runtime
                    ) {
                        observed = value
                    } else {
                        observed = nil
                    }
                    restoration = ViewRestoration(
                        attempted: true,
                        confirmed: observed == entryView,
                        observedStructure: observed?.rawValue,
                        entryView: entryView
                    )
                }
            } else {
                restoration = nil
            }
            return .refused(failure, restoration: restoration)
        }
    }

    /// The native editor is signaled by a parameter-bearing slider. A described
    /// slider anywhere in the window is Editor evidence and wins over every
    /// table shape. Controls is confirmed only by one AXTable containing at
    /// least one row with one cell, one nonempty AXStaticText label, and a
    /// control in that label's sibling subtree. With no AXTable, Editor is
    /// confirmed by that observed absence.
    ///
    /// A successful nonempty AXDescription is positive Editor evidence. Once
    /// observed, it wins immediately over all later reads. Conversely, when no
    /// described slider was observed, a failed slider census leaves the view
    /// unknown. Description failures also refuse by default. A caller with a
    /// fresh header-bound read witness can corroborate Editor through complete
    /// absence of any table, or Controls through a bound parameter row and an
    /// agreeing unique View switcher. Default writers retain strict refusal.
    ///
    /// Measured 2026-09-02, Compressor editor window "Absolute Zero": one
    /// AXTable at depth 2 had AXRows status 0 and 29 rows; every row had exactly
    /// one AXCell. `row[12]` was AXRow → AXCell → AXStaticText "Limiter On:"
    /// and AXCheckBox value "0" as siblings. `row[0]` was AXRow → AXCell →
    /// AXStaticText "Threshold:", an AXGroup-wrapped AXSlider, and a bare
    /// AXSlider with AXValueIndicator. No measured row used sibling AXCells for
    /// label/control. The two slider-shaped candidates are intentionally still
    /// ambiguous; this locator never chooses one by traversal position.
    private static func observedView(
        in window: AXUIElement,
        windowRefresher: @escaping () -> AXUIElement?,
        headerBoundUndescribedView: ((PluginWindowView) -> Bool)? = nil,
        observingWindow: ((AXUIElement) -> Void)? = nil,
        observeTable: ((ControlsTableEvidence) -> Void)? = nil,
        runtime: AXHelpers.Runtime
    ) -> Result<PluginWindowView?, ViewEvidenceReadFailure> {
        var attempts = 0
        while true {
            attempts += 1
            let currentWindow = refreshedWindow(window, windowRefresher: windowRefresher)
            observingWindow?(currentWindow)
            let observation = observedViewOnce(
                in: currentWindow, headerBoundUndescribedView: headerBoundUndescribedView,
                observeTable: observeTable, runtime: runtime)
            switch observation {
            case .success:
                return observation
            case let .failure(error):
                guard let source = error.invalidUIElementSource else {
                    return observation
                }
                guard attempts <= viewEvidenceInvalidUIElementExtraAttempts else {
                    return .failure(.invalidUIElementRereadExhausted(source, attempts: attempts))
                }
                Thread.sleep(forTimeInterval: viewEvidenceInvalidUIElementRereadPause)
            }
        }
    }

    /// Preserve the first table failure. Reopening the row locator could turn
    /// a transient read failure into a different observation.
    private static func observedViewOnce(
        in window: AXUIElement,
        headerBoundUndescribedView: ((PluginWindowView) -> Bool)? = nil,
        observeTable: ((ControlsTableEvidence) -> Void)? = nil,
        runtime: AXHelpers.Runtime
    ) -> Result<PluginWindowView?, ViewEvidenceReadFailure> {
        switch describedNativeEditorSliderEvidence(in: window, runtime: runtime) {
        case .described:
            return .success(.editor)
        case let .readFailed(error):
            if case .sliderDescription = error, let witness = headerBoundUndescribedView {
                switch controlsTableEvidence(in: window, runtime: runtime) {
                case .noTable:
                    let before = witness(.editor)
                    if before {
                        let afterStructure = controlsTableEvidence(in: window, runtime: runtime)
                        if case .noTable = afterStructure, witness(.editor) { return .success(.editor) }
                        // A proven structural change during our view selection
                        // is not a failed attribute read. Wait for a stable view.
                        if case .controls = afterStructure, witness(.editor) { return .success(nil) }
                        noteUnconfirmedBoundView("editor second_structure=\(afterStructure)")
                    } else {
                        noteUnconfirmedBoundView("editor header_witness=false")
                    }
                case .controls:
                    // The read caller corroborates its named row, while the
                    // host's uniquely bound View switcher corroborates Controls.
                    // Neither a title nor an unrelated table suffices alone.
                    let rowBound = witness(.controls)
                    if rowBound {
                        switch measuredViewSwitcher(in: window, windowRefresher: { window }, runtime: runtime) {
                        case let .found(switcher, _):
                            let title = AXHelpers.getTitle(switcher, runtime: runtime)
                            if PluginWindowView.controls.labels.matches(title, mode: .exactStrict),
                               witness(.controls) { return .success(.controls) }
                            noteUnconfirmedBoundView("controls title=\(title ?? "<unread>")")
                        case let .refused(failure):
                            noteUnconfirmedBoundView("controls switcher=\(failure.observation)")
                        }
                    } else {
                        noteUnconfirmedBoundView("controls row_witness=false")
                    }
                case .unconfirmed, .rowsUnreadable, .settling:
                    let shape = viewStructureObservation(in: window, waitedMilliseconds: 0, runtime: runtime)
                    noteUnconfirmedBoundView("unconfirmed tables=\(shape.tableCount) rows=\(shape.rowCount)")
                }
            }
            return .failure(error)
        case .notDescribed:
            break
        }
        let table = controlsTableEvidence(in: window, runtime: runtime)
        switch table {
        case .controls:
            return .success(.controls)
        case .noTable:
            return .success(.editor)
        case .unconfirmed, .rowsUnreadable, .settling:
            observeTable?(table)
            return .success(nil)
        }
    }

    private static func noteUnconfirmedBoundView(_ observation: String) {
        FileHandle.standardError.write(Data("[BoundPluginView] \(observation)\n".utf8))
    }

    private enum SliderEvidence {
        case described
        case notDescribed
        case readFailed(ViewEvidenceReadFailure)
    }

    /// Scan until a described slider establishes Editor. Keep reading after an
    /// earlier failure so a later positive observation wins; if none is found,
    /// preserve the first failed read instead of treating it as negative evidence.
    private static func describedNativeEditorSliderEvidence(
        in window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> SliderEvidence {
        let sliders: [AXUIElement]
        switch AXLogicProElements.pluginEditorCensus(in: window, role: kAXSliderRole, runtime: runtime) {
        case let .success(census):
            sliders = census.matches
        case let .failure(error):
            return .readFailed(.sliderCensus(error))
        }
        var firstFailure: ViewEvidenceReadFailure?
        for slider in sliders {
            switch descriptionResult(of: slider, runtime: runtime) {
            case let .success(description):
                if !(description?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
                    return .described
                }
            case let .failure(error):
                if firstFailure == nil {
                    firstFailure = .sliderDescription(error)
                }
            }
        }
        return firstFailure.map(SliderEvidence.readFailed) ?? .notDescribed
    }

    /// A view pick can re-render the editor subtree. Never carry the old
    /// AXMenuButton over that boundary: bind a current, uniquely described
    /// switcher immediately before every AXPress, including restoration.
    private enum MeasuredViewSwitcherResult {
        case found(AXUIElement, in: AXUIElement)
        case refused(ViewSwitchFailure)
    }

    private static func measuredViewSwitcher(
        in window: AXUIElement,
        windowRefresher: @escaping () -> AXUIElement?,
        runtime: AXHelpers.Runtime
    ) -> MeasuredViewSwitcherResult {
        let retried = retryInvalidUIElementViewEvidence {
            let currentWindow = refreshedWindow(window, windowRefresher: windowRefresher)
            switch measuredViewSwitcherOnce(in: currentWindow, runtime: runtime) {
            case let .found(switcher, owner):
                return .success((switcher, owner))
            case let .refused(failure):
                return .failure(failure)
            }
        }
        switch retried {
        case let .success((switcher, owner)):
            return .found(switcher, in: owner)
        case let .failure(failure):
            return .refused(failure)
        }
    }

    private static func measuredViewSwitcherOnce(
        in window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> MeasuredViewSwitcherResult {
        let menuButtons: [AXUIElement]
        switch AXLogicProElements.pluginEditorCensus(in: window, role: kAXMenuButtonRole, runtime: runtime) {
        case let .success(census):
            menuButtons = census.matches
        case let .failure(error):
            return .refused(.viewEvidenceReadFailed(.switcherCensus(error)))
        }
        var measured: [AXUIElement] = []
        var firstSwitcherDescriptionReadFailure: AXHelpers.AXStatusError?
        for menuButton in menuButtons {
            let description: String?
            switch descriptionResult(of: menuButton, runtime: runtime) {
            case let .success(observed):
                description = observed
            case let .failure(error):
                firstSwitcherDescriptionReadFailure = firstSwitcherDescriptionReadFailure ?? error
                continue
            }
            if AXLocalePolicy.pluginWindowViewSwitcher.matches(description, mode: .exact) {
                measured.append(menuButton)
            }
        }
        if measured.count > 1 { return .refused(.viewSwitcherAmbiguous) }
        if let firstSwitcherDescriptionReadFailure {
            return .refused(.viewEvidenceReadFailed(.switcherDescription(firstSwitcherDescriptionReadFailure)))
        }
        guard let switcher = measured.first else {
            return .refused(menuButtons.isEmpty ? .viewSwitcherNotFound : .unmeasuredLocale)
        }
        return .found(switcher, in: window)
    }

    private static func retryInvalidUIElementViewEvidence<Value>(
        _ read: () -> Result<Value, ViewSwitchFailure>
    ) -> Result<Value, ViewSwitchFailure> {
        var attempts = 0
        while true {
            attempts += 1
            let result = read()
            switch result {
            case .success:
                return result
            case let .failure(failure):
                guard let source = failure.invalidUIElementSource else {
                    return result
                }
                guard attempts <= viewEvidenceInvalidUIElementExtraAttempts else {
                    return .failure(.viewEvidenceReadFailed(
                        .invalidUIElementRereadExhausted(source, attempts: attempts)
                    ))
                }
                Thread.sleep(forTimeInterval: viewEvidenceInvalidUIElementRereadPause)
            }
        }
    }

    private static func refreshedWindow(
        _ fallback: AXUIElement,
        windowRefresher: @escaping () -> AXUIElement?
    ) -> AXUIElement {
        windowRefresher() ?? fallback
    }

    private static func switchView(
        to targetView: PluginWindowView,
        in window: AXUIElement,
        windowRefresher: @escaping () -> AXUIElement?,
        menuAppearanceTimeout: TimeInterval,
        confirmationTimeout: TimeInterval,
        forceSelection: Bool = false,
        allowingChanges: () -> Bool = { true },
        headerBoundUndescribedView: ((PluginWindowView) -> Bool)? = nil,
        observingPickBoundary: ((ViewPickBoundary) -> Void)? = nil,
        runtime: AXHelpers.Runtime
    ) -> ViewChangeResult {
        if !forceSelection {
            // Preserve the fail-closed preflight: if no uniquely described
            // switcher can be read, refuse before treating a concurrent view
            // observation as a reason to skip selection. Do not retain this
            // element, though; the action below measures it again after the
            // view check in case Logic re-rendered in between.
            switch measuredViewSwitcher(
                in: window,
                windowRefresher: windowRefresher,
                runtime: runtime
            ) {
            case .found:
                break
            case let .refused(error):
                return .refused(error, targetSelectionAttempted: false)
            }
            switch observedView(
                in: window,
                windowRefresher: windowRefresher,
                headerBoundUndescribedView: headerBoundUndescribedView,
                runtime: runtime
            ) {
            case let .success(.some(observed)) where observed == targetView:
                return .confirmed(switched: false)
            case let .failure(error):
                return .refused(.viewEvidenceReadFailed(error), targetSelectionAttempted: false)
            case .success:
                break
            }
        }

        let switcher: AXUIElement, owner: AXUIElement
        switch measuredViewSwitcher(
            in: window,
            windowRefresher: windowRefresher,
            runtime: runtime
        ) {
        case let .found(observed, observedWindow):
            switcher = observed
            owner = observedWindow
        case let .refused(error):
            return .refused(error, targetSelectionAttempted: false)
        }

        // AX's action status is intentionally not the verdict. Live Logic
        // reveals this app-wide menu after AXPress, and its entry accepts only
        // AXPick; no retry ladder can turn another protocol into evidence.
        // A refresh can return a different window even when the original
        // editor passes its own authorization. Bind the actual receiver.
        func ownsSwitcher() -> Bool {
            guard allowingChanges(), let current = windowRefresher(), CFEqual(current, owner),
                  case let .found(button, _) = measuredViewSwitcherOnce(in: current, runtime: runtime),
                  CFEqual(button, switcher) else { return false }
            return AccessibilityChannel.pluginOperationIsCurrent()
        }
        guard ownsSwitcher() else { return .refused(.contextOwnershipEnded, targetSelectionAttempted: false) }
        _ = AXHelpers.performAction(switcher, kAXPressAction as String, runtime: runtime)
        let menus: [AXUIElement]
        switch waitForScopedViewMenu(
            under: switcher,
            timeout: menuAppearanceTimeout,
            runtime: runtime
        ) {
        case let .found(observed):
            menus = observed
        case .deadlineExpired:
            return .refused(.viewMenuDidNotAppearBeforeDeadline, targetSelectionAttempted: false)
        case let .readFailed(error):
            return .refused(.viewMenuReadFailed(error), targetSelectionAttempted: false)
        }
        guard menus.count == 1, let menu = menus.first else {
            return .refused(.viewMenuAmbiguous, targetSelectionAttempted: false)
        }
        let entries: [AXUIElement]
        switch AXLocalePolicy.censusDescendantResult(
            of: menu,
            role: kAXMenuItemRole,
            matching: targetView.labels,
            maxDepth: 3,
            runtime: runtime
        ) {
        case let .success(census):
            entries = census.matches
        case let .failure(error):
            return .refused(.viewEvidenceReadFailed(.menuItemCensus(error)), targetSelectionAttempted: false)
        }
        guard entries.count == 1, let target = entries.first else {
            return .refused(entries.isEmpty
                ? .viewMenuItemNotFound(targetView)
                : .viewMenuItemAmbiguous(targetView),
                targetSelectionAttempted: false
            )
        }
        switch AXHelpers.getAttributeResult(
            target,
            kAXEnabledAttribute as String,
            runtime: runtime
        ) as Result<Bool?, AXHelpers.AXStatusError> {
        case .success(.some(true)):
            break
        case .success:
            return .refused(.viewMenuItemDisabled(targetView), targetSelectionAttempted: false)
        case let .failure(error):
            return .refused(.viewEvidenceReadFailed(.menuItemEnabled(error)), targetSelectionAttempted: false)
        }
        guard allowingChanges() else { return .refused(.contextOwnershipEnded, targetSelectionAttempted: false) }
        observingPickBoundary?(.willPick)
        guard ownsSwitcher(),
              case .success(.some(true)) = AXHelpers.getAttributeResult(
                target, kAXEnabledAttribute as String, runtime: runtime
              ) as Result<Bool?, AXHelpers.AXStatusError>,
              case .success(let currentMenus) = scopedViewMenus(under: switcher, runtime: runtime),
              currentMenus.count == 1, CFEqual(currentMenus[0], menu),
              case .success(let currentItems) = AXLocalePolicy.censusDescendantResult(
                of: menu, role: kAXMenuItemRole, matching: targetView.labels, maxDepth: 3, runtime: runtime),
              currentItems.matches.count == 1, CFEqual(currentItems.matches[0], target),
              AccessibilityChannel.pluginOperationIsCurrent() else {
            return .refused(.contextOwnershipEnded, targetSelectionAttempted: false)
        }
        _ = AXHelpers.performAction(target, kAXPickAction as String, runtime: runtime)
        observingPickBoundary?(.didPick)
        switch waitForView(
            targetView,
            in: window,
            windowRefresher: windowRefresher,
            timeout: confirmationTimeout,
            headerBoundUndescribedView: headerBoundUndescribedView,
            observingWindow: {
                observingPickBoundary?(.didObserveDuringConfirmation(AXUIElementSendable($0)))
            },
            runtime: runtime
        ) {
        case let .confirmed(confirmedWindow):
            observingPickBoundary?(.didConfirm(confirmedWindow))
            break
        case let .deadlineExpired(observed):
            return .refused(
                .viewStructureDidNotConfirm(targetView, observed),
                targetSelectionAttempted: true
            )
        case let .readFailed(error):
            return .refused(.viewEvidenceReadFailed(error), targetSelectionAttempted: true)
        }
        return .confirmed(switched: true)
    }

    /// Measured on the live Compressor on 2026-09-03 with a 25 ms poll:
    /// AXPress → scoped View menu was 28–46 ms across ten switches (and 32–46
    /// ms across five first switches immediately after opening the editor).
    private static let viewMenuAppearanceTimeout: TimeInterval = 2.0
    private static let viewMenuAppearancePollInterval: TimeInterval = 0.05
    /// Measured on the live Compressor on 2026-09-03 with a 25 ms poll:
    /// AXPick → structural confirmation was 527–785 ms across ten switches;
    /// five first switches immediately after opening the editor were 529–711
    /// ms. Three seconds is about a 4× margin over the 785 ms maximum, not an
    /// unmeasured timing increase.
    private static let viewConfirmationTimeout: TimeInterval = 3.0
    private static let viewConfirmationPollInterval: TimeInterval = 0.05
    /// `kAXErrorInvalidUIElement` (-25202) is a view re-render invalidating an
    /// in-flight structural census, not proof of an absent control. On
    /// 2026-09-03 AXPick → structure settled in 527–785 ms, so each of the two
    /// bounded re-reads pauses for this measured 50 ms confirmation-poll step.
    private static let viewEvidenceInvalidUIElementExtraAttempts = 2
    private static let viewEvidenceInvalidUIElementRereadPause = viewConfirmationPollInterval

    private enum ScopedViewMenuWaitResult {
        case found([AXUIElement])
        case deadlineExpired
        case readFailed(AXHelpers.AXStatusError)
    }

    /// The view menu is created below the switcher asynchronously. Preserve an
    /// unreadable AX subtree as a refusal instead of treating it as an empty
    /// menu and incorrectly claiming its appearance timed out.
    private static func waitForScopedViewMenu(
        under switcher: AXUIElement,
        timeout: TimeInterval,
        runtime: AXHelpers.Runtime
    ) -> ScopedViewMenuWaitResult {
        let deadline = Date().addingTimeInterval(max(0, timeout))
        repeat {
            switch scopedViewMenus(under: switcher, runtime: runtime) {
            case let .success(menus) where !menus.isEmpty:
                return .found(menus)
            case .success:
                break
            case let .failure(error):
                return .readFailed(error)
            }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { break }
            Thread.sleep(forTimeInterval: min(viewMenuAppearancePollInterval, remaining))
        } while Date() < deadline
        return .deadlineExpired
    }

    private static func scopedViewMenus(
        under switcher: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Result<[AXUIElement], AXHelpers.AXStatusError> {
        var menus: [AXUIElement] = []
        if let error = collectScopedViewMenus(
            below: switcher,
            remainingDepth: 4,
            runtime: runtime,
            into: &menus
        ) {
            return .failure(error)
        }
        return .success(menus)
    }

    private static func collectScopedViewMenus(
        below element: AXUIElement,
        remainingDepth: Int,
        runtime: AXHelpers.Runtime,
        into menus: inout [AXUIElement]
    ) -> AXHelpers.AXStatusError? {
        guard remainingDepth > 0 else { return nil }
        let children: [AXUIElement]
        switch AXHelpers.childrenResult(element, runtime: runtime) {
        case let .success(observed):
            children = observed
        case let .failure(error) where error.isDefinitiveAbsence:
            return nil
        case let .failure(error):
            return error
        }
        for child in children {
            let role: String?
            switch AXHelpers.getAttributeResult(
                child,
                kAXRoleAttribute as String,
                runtime: runtime
            ) as Result<String?, AXHelpers.AXStatusError> {
            case let .success(observed):
                role = observed
            case let .failure(error) where error.isDefinitiveAbsence:
                role = nil
            case let .failure(error):
                return error
            }
            if role == (kAXMenuRole as String) {
                menus.append(child)
            }
            if let error = collectScopedViewMenus(
                below: child,
                remainingDepth: remainingDepth - 1,
                runtime: runtime,
                into: &menus
            ) {
                return error
            }
        }
        return nil
    }

    private static func waitForView(
        _ expected: PluginWindowView,
        in window: AXUIElement,
        windowRefresher: @escaping () -> AXUIElement?,
        timeout: TimeInterval,
        headerBoundUndescribedView: ((PluginWindowView) -> Bool)? = nil,
        observingWindow: ((AXUIElement) -> Void)? = nil,
        runtime: AXHelpers.Runtime
    ) -> ViewWaitResult {
        let started = Date()
        let deadline = started.addingTimeInterval(max(0, timeout))
        repeat {
            var observedWindow: AXUIElement?
            switch observedView(
                in: window,
                windowRefresher: windowRefresher,
                headerBoundUndescribedView: headerBoundUndescribedView,
                observingWindow: {
                    observedWindow = $0
                    observingWindow?($0)
                },
                runtime: runtime
            ) {
            case let .success(.some(observed)) where observed == expected:
                if let observedWindow {
                    return .confirmed(AXUIElementSendable(observedWindow))
                }
            case let .failure(error):
                return .readFailed(error)
            case .success:
                break
            }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { break }
            Thread.sleep(forTimeInterval: min(viewConfirmationPollInterval, remaining))
        } while Date() < deadline
        // Read a fresh structural snapshot *after* the deadline, rather than
        // reporting the previous poll as though it were an end-of-wait fact.
        let deadlineWindow = refreshedWindow(window, windowRefresher: windowRefresher)
        return .deadlineExpired(viewStructureObservation(
            in: deadlineWindow,
            waitedMilliseconds: Int((Date().timeIntervalSince(started) * 1_000).rounded()),
            runtime: runtime
        ))
    }

    private static func viewStructureObservation(
        in window: AXUIElement,
        waitedMilliseconds: Int,
        runtime: AXHelpers.Runtime
    ) -> ViewStructureObservation {
        let sliders: [AXUIElement]?
        switch AXLogicProElements.pluginEditorCensus(in: window, role: kAXSliderRole, runtime: runtime) {
        case let .success(census):
            sliders = census.matches
        case .failure:
            sliders = nil
        }
        let describedSliderCount: Int?
        if let sliders {
            var count = 0
            var descriptionWasUnreadable = false
            for slider in sliders {
                switch descriptionResult(of: slider, runtime: runtime) {
                case let .success(description):
                    if !(description?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) {
                        count += 1
                    }
                case .failure:
                    descriptionWasUnreadable = true
                }
            }
            describedSliderCount = descriptionWasUnreadable ? nil : count
        } else {
            describedSliderCount = nil
        }

        let tables: [AXUIElement]?
        switch AXLogicProElements.pluginEditorCensus(in: window, role: kAXTableRole, runtime: runtime) {
        case let .success(census):
            tables = census.matches
        case .failure:
            tables = nil
        }
        let rowCount: Int?
        if let tables {
            var count = 0
            var rowsWereUnreadable = false
            for table in tables {
                switch controlsRows(in: table, runtime: runtime) {
                case let .success(rows):
                    count += rows.count
                case .failure:
                    rowsWereUnreadable = true
                }
            }
            rowCount = rowsWereUnreadable ? nil : count
        } else {
            rowCount = nil
        }
        return ViewStructureObservation(
            tableCount: tables?.count,
            rowCount: rowCount,
            describedSliderCount: describedSliderCount,
            waitedMilliseconds: waitedMilliseconds
        )
    }

    private enum ControlsTableEvidence: Equatable {
        case rowsUnreadable
        case settling
        case controls
        case noTable
        case unconfirmed
    }

    private static func controlsTableEvidence(
        in window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> ControlsTableEvidence {
        let tables: [AXUIElement]
        switch AXLogicProElements.pluginEditorCensus(in: window, role: kAXTableRole, runtime: runtime) {
        case let .success(census):
            tables = census.matches
        case .failure:
            return .unconfirmed
        }
        if tables.isEmpty { return .noTable }
        guard tables.count == 1, let table = tables.first else { return .unconfirmed }
        let rows: [AXUIElement]
        switch controlsRows(in: table, runtime: runtime) {
        case let .success(observed):
            rows = observed
        case .failure:
            return .rowsUnreadable
        }
        // Heading and section rows have no interactive control in the live
        // table. A Controls view is bound by the presence of at least one
        // measured label/control pair, not by requiring every row to be one.
        // A failed row read is not negative evidence and cannot erase a pair
        // observed in another row; without a pair, the table remains
        // unconfirmed rather than becoming Editor evidence.
        var everyRowRead = true
        for row in rows {
            switch rowCarriesParameterPair(row, runtime: runtime) {
            case .success(true):
                return .controls
            case .success(false):
                continue
            case .failure:
                everyRowRead = false
            }
        }
        return everyRowRead ? .settling : .rowsUnreadable
    }

    /// One AX control can have only one physical owner. Seed the census
    /// with direct window children (including bypass), then add every row
    /// before trusting a label. A second CF wrapper can name the same control.
    struct ControlOwnership {
        private var seen = AXHelpers.ElementIdentitySet()
        private var shared = AXHelpers.ElementIdentitySet()

        init?(in window: AXUIElement, runtime: AXHelpers.Runtime) {
            guard case let .success(header) = AXHelpers.childrenResult(window, runtime: runtime) else { return nil }
            for element in header { record(element) }
        }

        @discardableResult mutating func record(_ control: AXUIElement) -> Bool {
            if seen.insert(control) { return true }
            shared.insert(control)
            return false
        }

        func isUnique(_ control: AXUIElement) -> Bool {
            seen.contains(control) && !shared.contains(control)
        }
    }

    /// Resolve a row-label address without positional fallbacks. A candidate
    /// means any interactive AX role that could share the row, so a checkbox
    /// cannot win merely because it happened to be first beside an unqualified
    /// control.
    ///
    /// An AXTable is not structurally self-identifying as the parameter table.
    /// The guarantee here is deliberately limited: the caller has already
    /// bound the window by plug-in header identity, this window has exactly one
    /// AXTable, and the selected AXRow label equals the catalogued parameter's
    /// `controlsViewRowLabel`. AX exposes no stronger table identity fact. In
    /// particular, this does not claim that an unrelated one-table plug-in
    /// window can be distinguished by table structure alone.
    static func rowControls(
        label requestedLabel: String,
        section: String? = nil,
        in window: AXUIElement,
        forCheckboxRead: Bool = false,
        runtime: AXHelpers.Runtime = .production
    ) -> Result<[AXUIElement], LocatorFailure> {
        let tables: [AXUIElement]
        switch AXLogicProElements.pluginEditorCensus(in: window, role: kAXTableRole, runtime: runtime) {
        case let .success(census):
            tables = census.matches
        case .failure:
            return .failure(.accessibilityReadFailed)
        }
        guard tables.count == 1, let table = tables.first else {
            return .failure(tables.isEmpty ? .controlsViewTableNotFound : .controlsViewTableAmbiguous)
        }
        let rows: [AXUIElement]
        switch controlsRows(in: table, runtime: runtime) {
        case let .success(observed):
            rows = observed
        case let .failure(error):
            return .failure(error == .malformedAttribute
                ? .accessibilityReadMalformed
                : .accessibilityReadFailed)
        }
        guard !rows.isEmpty else {
            return .failure(.controlsViewTableNotFound)
        }

        let target = normalizedLabel(requestedLabel, acceptFullWidth: false)
        var matchingRows: [[AXUIElement]] = []
        guard var ownership = ControlOwnership(in: window, runtime: runtime) else {
            return .failure(.accessibilityReadFailed)
        }
        var sawMissingLabel = false
        var sawAmbiguousLabel = false
        let requiredSection = section.map { normalizedLabel($0, acceptFullWidth: false) }
        var inSection = false
        var sawSection = false
        for row in rows {
            let rowRole: String?
            switch roleResult(of: row, runtime: runtime) {
            case let .success(observed):
                rowRole = observed
            case .failure:
                return .failure(.accessibilityReadFailed)
            }
            guard rowRole == (kAXRowRole as String) else {
                return .failure(.rowStructureInvalid)
            }
            let cells: [AXUIElement]
            switch rowCells(in: row, requireOnlyCells: true, runtime: runtime) {
            case let .success(observed):
                cells = observed
            case let .failure(error):
                return .failure(error == .malformedAttribute ? .rowStructureInvalid : .accessibilityReadFailed)
            }
            guard !cells.isEmpty else {
                return .failure(.rowStructureInvalid)
            }
            let labels: [RowLabel]
            switch rowLabels(in: cells, runtime: runtime) {
            case let .success(observed):
                labels = observed
            case .failure:
                return .failure(.accessibilityReadFailed)
            }
            // Both Chinese Controls tables render a full-width separator.
            // Count these rows for ambiguity even when writes cannot use them.
            var matches = false
            for label in labels {
                let raw = label.value
                let name = normalizedLabel(raw)
                if name == target {
                    guard labels.count == 1 else { return .failure(.rowLabelAmbiguous) }
                    guard forCheckboxRead || requiredSection != nil || !raw.hasSuffix("\u{FF1A}") else {
                        return .failure(.rowLabelAmbiguous)
                    }
                    matches = true
                } else if hasRepeatedSeparator(name, after: target) {
                    return .failure(.rowLabelAmbiguous)
                }
            }
            let label = labels.count == 1 ? labels.first : nil
            sawMissingLabel = sawMissingLabel || labels.isEmpty
            sawAmbiguousLabel = sawAmbiguousLabel || labels.count > 1
            if matches, cells.count != 1 { return .failure(.rowStructureInvalid) }

            // A stable value is still the wrong value if two rows point at
            // the same AX control. Include cells with no usable label in
            // this census and compare elements, not their text or values.
            var hasControls = false
            for cell in cells {
                let excludedLabel = matches ? label?.element : nil
                switch candidateControls(beside: excludedLabel, in: cell, runtime: runtime) {
                case let .success(controls):
                    if !controls.isEmpty { hasControls = true }
                    for control in controls { ownership.record(control) }
                    if matches { matchingRows.append(controls) }
                case let .failure(error):
                    return .failure(error == .malformedAttribute ? .rowStructureInvalid : .accessibilityReadFailed)
                }
            }
            // Section headings have a label and no control. An unreadable
            // boundary cannot extend the preceding section to a generic row.
            if let requiredSection {
                if matches && !inSection { return .failure(.rowLabelNotFound) }
                if labels.contains(where: { normalizedLabel($0.value, acceptFullWidth: false) == requiredSection }) {
                    guard !sawSection, !hasControls, cells.count == 1, labels.count == 1 else {
                        return .failure(.rowLabelAmbiguous)
                    }
                    sawSection = true
                    inSection = true
                } else if !hasControls || label == nil {
                    inSection = false
                }
            }
        }

        guard matchingRows.count == 1, let controls = matchingRows.first else {
            if matchingRows.count > 1 {
                return .failure(.rowLabelAmbiguous)
            }
            if sawAmbiguousLabel { return .failure(.rowLabelAmbiguous) }
            if sawMissingLabel { return .failure(.rowLabelMissing) }
            return .failure(.rowLabelNotFound)
        }
        guard controls.allSatisfy(ownership.isUnique) else { return .failure(.controlAmbiguous) }
        return .success(controls)
    }

    static func locate(
        label requestedLabel: String,
        in window: AXUIElement,
        forCheckboxRead: Bool = false,
        runtime: AXHelpers.Runtime = .production
    ) -> LocateResult {
        let controls: [AXUIElement]
        switch rowControls(
            label: requestedLabel, in: window, forCheckboxRead: forCheckboxRead, runtime: runtime
        ) {
        case let .success(observed): controls = observed
        case let .failure(error): return .refused(error)
        }
        guard controls.count == 1, let control = controls.first else {
            return .refused(controls.isEmpty ? .controlMissing : .controlAmbiguous)
        }
        let role: String?
        switch roleResult(of: control, runtime: runtime) {
        case let .success(observed):
            role = observed
        case .failure:
            return .refused(.accessibilityReadFailed)
        }
        if role == (kAXCheckBoxRole as String) {
            return .found(.checkBox(control))
        }
        if role == (kAXSliderRole as String) {
            return .found(.slider)
        }
        if role == (kAXPopUpButtonRole as String) {
            return .found(.popup)
        }
        return .found(.unsupported)
    }

    /// A press status of zero is not success evidence. The checkbox must read
    /// back as *changed* and equal to the requested state. Any failed
    /// verification compensates only when the observed first read differs from
    /// the readable pre-press state; a no-op needs no second actuation.
    static func pressAndVerify(
        _ checkbox: AXUIElement,
        requested: Bool,
        runtime: AXHelpers.Runtime = .production,
        allowingPress: (Bool) -> Bool = { _ in true }
    ) -> ToggleResult {
        let before: Bool
        switch AXValueExtractors.extractButtonStateResult(checkbox, runtime: runtime) {
        case let .success(.some(observed)):
            before = observed
        case .success(.none):
            return ToggleResult(
                verified: false,
                pressAttempted: false,
                before: nil,
                observedAfterPress: nil,
                restoreAttempted: false,
                restoreObserved: nil,
                restoreObservedValue: nil,
                refusal: "the Controls-view AXCheckBox AXValue could not be read before AXPress"
            )
        case let .failure(error):
            return ToggleResult(
                verified: false,
                pressAttempted: false,
                before: nil,
                observedAfterPress: nil,
                restoreAttempted: false,
                restoreObserved: nil,
                restoreObservedValue: nil,
                refusal: "the Controls-view AXCheckBox AXValue read failed before AXPress (status \(error.diagnosticLabel))"
            )
        }
        guard allowingPress(before), AccessibilityChannel.pluginOperationIsCurrent() else {
            return ToggleResult(verified: false, pressAttempted: false, before: before,
                observedAfterPress: before, restoreAttempted: false, restoreObserved: nil,
                restoreObservedValue: nil,
                refusal: "the approved before-state, target or operation ownership ended before AXPress")
        }
        guard before != requested else {
            return ToggleResult(
                verified: true,
                pressAttempted: false,
                before: before,
                observedAfterPress: before,
                restoreAttempted: false,
                restoreObserved: before,
                restoreObservedValue: before,
                refusal: nil
            )
        }

        _ = AXHelpers.performAction(checkbox, kAXPressAction as String, runtime: runtime)
        let after: Bool?
        let afterReadFailure: AXHelpers.AXStatusError?
        switch AXValueExtractors.extractButtonStateResult(checkbox, runtime: runtime) {
        case let .success(observed):
            after = observed
            afterReadFailure = nil
        case let .failure(error):
            after = nil
            afterReadFailure = error
        }
        if after == requested, after != before {
            return ToggleResult(
                verified: true,
                pressAttempted: true,
                before: before,
                observedAfterPress: after,
                restoreAttempted: false,
                restoreObserved: nil,
                restoreObservedValue: nil,
                refusal: nil
            )
        }

        // A readable pre-press state proves this first press was a no-op. Do
        // not send an unnecessary second press: it could be the first one that
        // lands and would change a request that must return failure.
        if after == before {
            return ToggleResult(
                verified: false,
                pressAttempted: true,
                before: before,
                observedAfterPress: after,
                restoreAttempted: false,
                restoreObserved: true,
                restoreObservedValue: before,
                refusal: "the Controls-view AXCheckBox did not change to the requested state after AXPress; the observed state already equals the pre-press state, so no compensating press was sent"
            )
        }

        // Every readable Boolean is either the requested state or the original
        // state, handled above. An unknown state cannot authorize an inverse:
        // another toggle could be the first one that lands or undo a user edit.
        let refusal: String
        if let afterReadFailure {
            refusal = "the Controls-view AXCheckBox AXValue read failed after AXPress (status \(afterReadFailure.diagnosticLabel)); no inverse was sent because the current state is unknown"
        } else {
            refusal = "the Controls-view AXCheckBox state was unreadable after AXPress; AX status is not confirmation, and no inverse was sent"
        }
        return ToggleResult(
            verified: false,
            pressAttempted: true,
            before: before,
            observedAfterPress: after,
            restoreAttempted: false,
            restoreObserved: nil,
            restoreObservedValue: nil,
            refusal: refusal
        )
    }

    /// `AXRows` has two absence answers: a successful empty attribute and the
    /// `noValue`/`attributeUnsupported` AX statuses. Only those answers may use
    /// AXChildren as the alternate table representation; every other status is
    /// a read failure and therefore cannot establish a Controls table.
    static func controlsRows(
        in table: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Result<[AXUIElement], AXHelpers.AXStatusError> {
        func directRows() -> Result<[AXUIElement], AXHelpers.AXStatusError> {
            directChildrenWithRoles(of: table, runtime: runtime).flatMap { children in
                var rows: [AXUIElement] = []
                for child in children {
                    if child.role == (kAXRowRole as String) {
                        rows.append(child.element)
                        continue
                    }
                    // Compressor and ChromaVerb expose an empty AXColumn beside
                    // the rows. A wrapper with children could hide a competing row.
                    guard child.role == (kAXColumnRole as String) else {
                        return .failure(.malformedAttribute)
                    }
                    switch AXHelpers.childrenResult(child.element, runtime: runtime) {
                    case let .success(cells) where cells.isEmpty: continue
                    case let .failure(error) where error.isDefinitiveAbsence: continue
                    case let .failure(error): return .failure(error)
                    case .success: return .failure(.malformedAttribute)
                    }
                }
                return .success(rows)
            }
        }
        switch AXHelpers.getAXUIElementArrayRead(table, kAXRowsAttribute as String, runtime: runtime) {
        case let .success(.elements(rows)):
            // A populated AXRows can omit a second row that owns the same
            // control. Compare physical rows before trusting either list.
            return directRows().flatMap { children in
                guard children.count == rows.count,
                      zip(children, rows).allSatisfy({ CFEqual($0, $1) }) else {
                    return .failure(.malformedAttribute)
                }
                return .success(rows)
            }
        case .success(.absent):
            return directRows()
        case .failure(let error) where error.isDefinitiveAbsence:
            return directRows()
        case .success(.malformed):
            return .failure(.malformedAttribute)
        case let .failure(error):
            return .failure(error)
        }
    }

    private struct RowLabel {
        let cell: AXUIElement
        let element: AXUIElement
        let value: String
    }

    private typealias ElementRole = (element: AXUIElement, role: String?)

    private static func rowCells(
        in row: AXUIElement,
        requireOnlyCells: Bool = false,
        runtime: AXHelpers.Runtime
    ) -> Result<[AXUIElement], AXHelpers.AXStatusError> {
        directChildrenWithRoles(of: row, runtime: runtime).flatMap { children in
            let cells = children.compactMap { element, role in
                role == (kAXCellRole as String) ? element : nil
            }
            // A wrapper could hide a cell sharing the target's slider.
            if requireOnlyCells, cells.count != children.count { return .failure(.malformedAttribute) }
            return .success(cells)
        }
    }

    private static func rowLabels(
        in cells: [AXUIElement],
        runtime: AXHelpers.Runtime
    ) -> Result<[RowLabel], AXHelpers.AXStatusError> {
        var labels: [RowLabel] = []
        for cell in cells {
            let children: [ElementRole]
            switch directChildrenWithRoles(of: cell, runtime: runtime) {
            case let .success(observed):
                children = observed
            case let .failure(error):
                return .failure(error)
            }
            for (element, role) in children where role == (kAXStaticTextRole as String) {
                let value: String?
                switch textValueResult(of: element, runtime: runtime) {
                case let .success(observed):
                    value = observed
                case let .failure(error):
                    return .failure(error)
                }
                let raw = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !raw.isEmpty && raw != ":" {
                    labels.append(RowLabel(cell: cell, element: element, value: raw))
                }
            }
        }
        return .success(labels)
    }

    static func candidateControls(
        beside label: AXUIElement?,
        in cell: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Result<[AXUIElement], AXHelpers.AXStatusError> {
        let siblings: [ElementRole]
        switch directChildrenWithRoles(of: cell, runtime: runtime) {
        case let .success(observed):
            siblings = observed
        case let .failure(error):
            return .failure(error)
        }
        // The cell can be reused between reading its label and looking for
        // the control. A replacement label cannot identify the same parameter.
        if let label {
            let texts = siblings.filter { $0.role == (kAXStaticTextRole as String) }
            guard texts.count == 1, let text = texts.first, CFEqual(text.element, label) else {
                return .failure(.malformedAttribute)
            }
        }
        var controls: [AXUIElement] = []
        for sibling in siblings {
            if let label, CFEqual(sibling.element, label) {
                // Only siblings of the label can supply a parameter. A
                // descendant of the label must never complete the shape.
                continue
            }
            switch collectCandidateControls(
                from: sibling.element,
                knownRole: sibling.role,
                remainingDepth: 5,
                runtime: runtime,
                into: &controls
            ) {
            case .success:
                continue
            case let .failure(error):
                return .failure(error)
            }
        }
        return .success(controls)
    }

    private static func rowCarriesParameterPair(
        _ row: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Result<Bool, AXHelpers.AXStatusError> {
        let role: String?
        switch roleResult(of: row, runtime: runtime) {
        case let .success(observed):
            role = observed
        case let .failure(error):
            return .failure(error)
        }
        guard role == (kAXRowRole as String) else { return .success(false) }
        let cells: [AXUIElement]
        switch rowCells(in: row, runtime: runtime) {
        case let .success(observed):
            cells = observed
        case let .failure(error):
            return .failure(error)
        }
        guard cells.count == 1 else { return .success(false) }
        let labels: [RowLabel]
        switch rowLabels(in: cells, runtime: runtime) {
        case let .success(observed):
            labels = observed
        case let .failure(error):
            return .failure(error)
        }
        guard labels.count == 1, let label = labels.first else { return .success(false) }
        // The classifier intentionally requires only a label/control relation,
        // while `locate` requires exactly one candidate before it can bind a
        // write. Thus the measured Threshold row helps prove Controls even
        // though its two slider-shaped candidates still refuse actuation.
        return candidateControls(beside: label.element, in: label.cell, runtime: runtime)
            .map { !$0.isEmpty }
    }

    private static func roleResult(
        of element: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Result<String?, AXHelpers.AXStatusError> {
        let read: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
            element,
            kAXRoleAttribute as String,
            runtime: runtime
        )
        switch read {
        case let .success(role):
            return .success(role)
        case let .failure(error) where error.isDefinitiveAbsence:
            return .success(nil)
        case let .failure(error):
            return .failure(error)
        }
    }

    private static func textValueResult(
        of element: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Result<String?, AXHelpers.AXStatusError> {
        let read: Result<AnyObject?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
            element,
            kAXValueAttribute as String,
            runtime: runtime
        )
        switch read {
        case let .success(value):
            return .success(value as? String)
        case let .failure(error) where error.isDefinitiveAbsence:
            return .success(nil)
        case let .failure(error):
            return .failure(error)
        }
    }

    private static func descriptionResult(
        of element: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Result<String?, AXHelpers.AXStatusError> {
        let read: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
            element,
            kAXDescriptionAttribute as String,
            runtime: runtime
        )
        switch read {
        case let .success(value):
            return .success(value)
        case let .failure(error) where error.isDefinitiveAbsence:
            return .success(nil)
        case let .failure(error):
            return .failure(error)
        }
    }

    private static func directChildrenWithRoles(
        of element: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Result<[ElementRole], AXHelpers.AXStatusError> {
        let children: [AXUIElement]
        switch AXHelpers.childrenResult(element, runtime: runtime) {
        case let .success(observed):
            children = observed
        case let .failure(error) where error.isDefinitiveAbsence:
            children = []
        case let .failure(error):
            return .failure(error)
        }
        var observed: [ElementRole] = []
        for child in children {
            switch roleResult(of: child, runtime: runtime) {
            case let .success(role):
                observed.append((child, role))
            case let .failure(error):
                return .failure(error)
            }
        }
        return .success(observed)
    }

    private static func descendantElements(
        of element: AXUIElement,
        maxDepth: Int,
        runtime: AXHelpers.Runtime
    ) -> Result<[ElementRole], AXHelpers.AXStatusError> {
        var found: [ElementRole] = []
        switch collectDescendantElements(
            below: element,
            remainingDepth: maxDepth,
            runtime: runtime,
            into: &found
        ) {
        case .success:
            return .success(found)
        case let .failure(error):
            return .failure(error)
        }
    }

    private static func collectDescendantElements(
        below element: AXUIElement,
        remainingDepth: Int,
        runtime: AXHelpers.Runtime,
        into found: inout [ElementRole]
    ) -> Result<Void, AXHelpers.AXStatusError> {
        guard remainingDepth > 0 else { return .success(()) }
        let children: [ElementRole]
        switch directChildrenWithRoles(of: element, runtime: runtime) {
        case let .success(observed):
            children = observed
        case let .failure(error):
            return .failure(error)
        }
        for child in children {
            found.append(child)
            switch collectDescendantElements(
                below: child.element,
                remainingDepth: remainingDepth - 1,
                runtime: runtime,
                into: &found
            ) {
            case .success:
                continue
            case let .failure(error):
                return .failure(error)
            }
        }
        return .success(())
    }

    private static func collectCandidateControls(
        from element: AXUIElement,
        knownRole: String?,
        remainingDepth: Int,
        runtime: AXHelpers.Runtime,
        into controls: inout [AXUIElement]
    ) -> Result<Void, AXHelpers.AXStatusError> {
        // We only recurse for a real child. At the limit this element
        // would be omitted, so its parent's control count is unproven.
        guard remainingDepth > 0 else { return .failure(.malformedAttribute) }
        if interactiveControlRoles.contains(knownRole ?? "") {
            controls.append(element)
        }
        let children: [ElementRole]
        switch directChildrenWithRoles(of: element, runtime: runtime) {
        case let .success(observed):
            children = observed
        case let .failure(error):
            return .failure(error)
        }
        for child in children {
            switch collectCandidateControls(
                from: child.element,
                knownRole: child.role,
                remainingDepth: remainingDepth - 1,
                runtime: runtime,
                into: &controls
            ) {
            case .success:
                continue
            case let .failure(error):
                return .failure(error)
            }
        }
        return .success(())
    }

    /// The first four roles are the Controls-view roles observed on 2026-09-02.
    /// The remaining standard interactive roles keep the cardinality rule
    /// fail-closed if a future UI exposes another control next to the checkbox.
    private static let interactiveControlRoles: Set<String> = [
        kAXCheckBoxRole as String,
        kAXSliderRole as String,
        kAXPopUpButtonRole as String,
        kAXRadioButtonRole as String,
        kAXButtonRole as String,
        kAXMenuButtonRole as String,
        kAXTextFieldRole as String,
        "AXComboBox",
        "AXIncrementor",
        "AXValueIndicator",
        "AXScrollBar",
    ]

    /// One separator has already been removed. Any remaining suffix
    /// made solely of separators and whitespace still competes for this row.
    private static func hasRepeatedSeparator(_ name: String, after target: String) -> Bool {
        guard name.hasPrefix(target) else { return false }
        let suffix = name.dropFirst(target.count)
        return !suffix.isEmpty && suffix.allSatisfy { $0 == ":" || $0 == "\u{FF1A}" || $0.isWhitespace }
    }

    private static func normalizedLabel(_ value: String, acceptFullWidth: Bool = true) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasSeparator = trimmed.hasSuffix(":") || (acceptFullWidth && trimmed.hasSuffix("\u{FF1A}"))
        let withoutColon = hasSeparator ? String(trimmed.dropLast()) : trimmed
        return withoutColon.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
