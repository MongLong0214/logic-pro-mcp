@preconcurrency import ApplicationServices
import Foundation

extension AccessibilityChannel {
    /// The caption of an output slot that Logic has not drawn yet ("output"). It names no destination.
    static func isGenericOutputCaption(_ label: String) -> Bool {
        AXLocalePolicy.outputPopupOutputSubmenuTitle.matches(label, mode: .exact)
            && OutputAssignment.observed(slotLabel: label) == nil
    }

    /// The Mixer one inspection may scroll, held by its window and document.
    struct MixerDrawTarget: @unchecked Sendable {
        let window: AXUIElement
        let mixer: AXUIElement
        let document: String

        init(_ association: HeldSelectionAssociation) {
            window = association.window; mixer = association.mixer; document = association.document
        }

        init(_ strip: AXMixerStripBinding.Binding) {
            window = strip.window; mixer = strip.mixer; document = strip.document
        }

        init?(runtime: AXLogicProElements.Runtime) {
            guard case .found(let window) = AXLogicProElements.arrangeWindowRead(runtime: runtime),
                  case .success(.some(let document)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime)
            else { return nil }
            // This look comes before the capture has retained anything. Reading Help here moved the focus.
            let outer = AXHelpers.HelpReadGuard.current
            let lookup = AXHelpers.HelpReadGuard.$current.withValue(.init(allowHelpReads: false, stop: { outer?.stopped == true })) {
                AXMixerStripBinding.currentMixerLookup(in: window, runtime: runtime)
            }
            guard case .found(let mixer) = lookup else { return nil }
            self.window = window; self.mixer = mixer; self.document = document
        }

        /// The same project in front, with no dialog over it.
        func isCurrent(runtime: AXLogicProElements.Runtime) -> Bool {
            guard (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  let pid = runtime.logicProPID(), runtime.focusedApplicationPID() == pid,
                  case .found(let current) = AXLogicProElements.arrangeWindowRead(runtime: runtime), CFEqual(current, window),
                  case .success(.some(let now)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime)
            else { return false }
            return now.utf8.elementsEqual(document.utf8) && !AXLogicProElements.dialogPresenceReason(runtime: runtime).isBlocked
        }
    }

    /// Whether a strip that is not wholly in view shows an empty or generic input or output slot: Logic
    /// fills them when it first draws the strip (LB-204).
    static func hiddenStripLacksRoute(in mixer: AXUIElement, runtime: AXHelpers.Runtime) -> Bool {
        guard let view = AXLogicProElements.elementFrame(mixer, runtime: runtime),
              let strips = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: mixer, runtime: runtime)?.strips
        else { return false }
        return strips.contains { strip in
            guard let frame = AXLogicProElements.elementFrame(strip, runtime: runtime),
                  frame.minX < view.minX || frame.maxX > view.maxX else { return false }
            switch AXLogicProElements.outputSlotReading(in: strip, runtime: runtime) {
            case .unreadable: return true
            case .destination(let label): if isGenericOutputCaption(label) { return true }
            case .noSlot: break
            }
            return AXLogicProElements.inputSlotReading(in: strip, runtime: runtime) == .unreadable
        }
    }

    static func noteDraw(_ draw: MixerDraw?, in effects: inout SessionPopulationObservation.UIEffects) {
        guard let draw else { return }
        if !effects.navigationPerformed { effects.restoration = "restored" }
        effects.navigationPerformed = true
        for step in ["mixer_scroll_to_output", "mixer_scroll_to_audio"] where !effects.attempted.contains(step) {
            effects.attempted.append(step); effects.changed.append(step)
        }
        guard !draw.restored else { return }
        if !effects.changed.contains("mixer_horizontal_viewport") { effects.changed.append("mixer_horizontal_viewport") }
        effects.restoration = "partially_restored"
        effects.mixerOriginBefore = effects.mixerOriginBefore ?? draw.before
        effects.mixerOriginAfter = draw.after
    }

    /// One visit of both ends of the Mixer for the routes that hidden strips do not show. Nil when none is
    /// missing or nothing could be scrolled. It guesses nothing: a strip still unread afterwards stays unread.
    static func drawHiddenRoutes(_ target: MixerDrawTarget, runtime: AXLogicProElements.Runtime,
                                 referenceIsCurrent: @Sendable () async -> Bool,
                                 stoppingWhen stop: @Sendable () -> Bool,
                                 timing: MixerPopupTiming = .live) async -> MixerDraw? {
        await drawMixerStrips(target.mixer, unread: {
            hiddenStripLacksRoute(in: target.mixer, runtime: runtime.ax)
        }, permitted: { _ in
            guard !stop(), target.isCurrent(runtime: runtime) else { return false }
            return await referenceIsCurrent()
        }, runtime: runtime.ax, timing: timing)
    }

    /// The same visit for a standalone routing write that found no readable receiver. A repair plan keeps its
    /// own scroll duty and is left alone.
    static func drawPeersForBus(of strip: AXMixerStripBinding.Binding,
                                runtime: AXLogicProElements.Runtime) async -> MixerDraw? {
        guard ApprovedSessionRepair.current == nil else { return nil }
        return await drawHiddenRoutes(.init(strip), runtime: runtime, referenceIsCurrent: { true },
                                      stoppingWhen: { Task.isCancelled || !OperationTraceContext.canPrepareMenu })
    }

    /// Whether a route that `rows` showed is no longer readable on the strip at the same place now. Only a
    /// strip outside the view can lose it.
    static func routesFaded(since rows: [ChannelStripState], strips: [AXUIElement],
                            in mixer: AXUIElement, runtime: AXHelpers.Runtime) -> Bool {
        guard rows.count == strips.count, let view = AXLogicProElements.elementFrame(mixer, runtime: runtime) else { return false }
        return zip(rows, strips).contains { row, strip in
            guard let frame = AXLogicProElements.elementFrame(strip, runtime: runtime),
                  frame.minX < view.minX || frame.maxX > view.maxX else { return false }
            if let label = row.output, !isGenericOutputCaption(label),
               AXLogicProElements.outputSlotReading(in: strip, runtime: runtime) != .destination(label) { return true }
            if let source = row.input,
               AXLogicProElements.inputSlotReading(in: strip, runtime: runtime) != .source(source) { return true }
            return false
        }
    }

    /// Which fields of which strips differ, without their values.
    static func changedStripFields(_ before: [ChannelStripState], _ after: [ChannelStripState]) -> String {
        func fields(_ row: ChannelStripState) -> [String: Any] {
            (try? JSONEncoder().encode(row)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        }
        return zip(before, after).enumerated().compactMap { index, pair -> String? in
            let old = fields(pair.0), new = fields(pair.1)
            let keys = Set(old.keys).union(new.keys).filter { (old[$0] as? NSObject)?.isEqual(new[$0]) != true }.sorted()
            return keys.isEmpty ? nil : "\(index):\(keys.joined(separator: ","))"
        }.prefix(6).joined(separator: ";")
    }

    /// The strips of one whole-project routing read. Opening a routing menu can make Logic replace every strip
    /// element, so a strip is followed by its place, and only when the whole sequence of names still agrees
    /// (`AXMixerStripBinding.isRedraw`).
    final class RoutingCensus: @unchecked Sendable {
        private(set) var scope: HeldSelectionAssociation
        private(set) var owners: [AXMixerStripBinding.Binding]
        private let labels: [String]

        init?(_ scope: HeldSelectionAssociation, rows: [ChannelStripState]) {
            let owners = rows.compactMap(\.physicalBinding)
            let labels = zip(rows, owners).compactMap { row, owner in
                row.name ?? (AXLogicProElements.isMasterStrip(owner.strip, runtime: scope.logic.ax) ? "" : nil)
            }
            guard !rows.isEmpty, owners.count == rows.count, labels.count == rows.count,
                  scope.strips.count == owners.count,
                  zip(owners, scope.strips).allSatisfy({ CFEqual($0.strip, $1) }) else { return nil }
            self.scope = scope; self.owners = owners; self.labels = labels
            scope.retainCensusLabels(rows)
        }

        /// The owners as Logic shows them now. False when the strips are not provably the same ones.
        func renew(observingScope: (HeldSelectionAssociation) -> Void) -> Bool {
            if scope.permitsRead() { return follow(scope.strips) }
            // The held scope ends at a redraw it did not cause itself. Read the same window again.
            guard let next = HeldSelectionAssociation(window: scope.window, logic: scope.logic,
                    expectedProject: nil, requiresProjectReference: false,
                    allowsSelectedChildRailEntry: true, allowsMixerGroupEntry: true),
                  CFEqual(next.mixer, scope.mixer), next.document.utf8.elementsEqual(scope.document.utf8),
                  next.headers.count == scope.headers.count,
                  zip(next.headers, scope.headers).allSatisfy({ CFEqual($0, $1) }),
                  next.originalIndex == scope.originalIndex else { return false }
            observingScope(next)
            guard follow(next.strips) else { return false }
            next.retainCensusLabels()
            scope = next
            return true
        }

        /// Continues in the scope of a renewal that an original header proved.
        func adopt(_ renewed: HeldSelectionAssociation) -> Bool {
            guard CFEqual(renewed.mixer, scope.mixer), renewed.document.utf8.elementsEqual(scope.document.utf8),
                  follow(renewed.strips) else { return false }
            scope = renewed
            return true
        }

        /// Moves the owners to `strips` when these are the same strips drawn again.
        func follow(_ strips: [AXUIElement]) -> Bool {
            guard strips.count == owners.count else { return false }
            if zip(owners, strips).allSatisfy({ CFEqual($0.strip, $1) }) { return true }
            guard AXMixerStripBinding.isRedraw(strips, of: owners.map(\.strip), labels: labels,
                                               runtime: scope.logic.ax) else { return false }
            owners = zip(owners, strips).map { .init(window: $0.window, mixer: $0.mixer, strip: $1, document: $0.document) }
            return true
        }

        /// The one strip Logic shows as selected, by place.
        func selectedRow() -> Int? {
            let strips = owners.map(\.strip)
            guard case .observed(let child) = AXMixerStripBinding.selectedChildRead(of: scope.mixer, census: strips,
                runtime: scope.logic.ax, permittingRead: {
                    (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil
                }) else { return nil }
            return strips.firstIndex { CFEqual($0, child) }
        }
    }

    /// Time for the routing menus that name neither a bus, a send nor the selected strip. What is left out
    /// is counted in the graph's coverage.
    static let optionalRoutingMenuBudget = Duration.seconds(8)
}
