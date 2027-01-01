import ApplicationServices
import AppKit
import Foundation

/// Region surface: enumerate arrange regions, move-to-playhead, and select-last.
extension AccessibilityChannel {
    // MARK: - Regions

    /// Read all regions (MIDI/audio clips) currently shown in the arrange area.
    ///
    /// Uses AX traversal: locate the "트랙 콘텐츠"/"Track Content" AXGroup, collect
    /// AXLayoutItem children whose AXHelp matches Logic's region-description pattern,
    /// and parse bar positions from the localized help string.
    ///
    /// A region midpoint must fall in exactly one row of the measured rail.
    /// Unassigned regions remain visible with index -1 and incomplete coverage.
    /// What the AX region enumeration can see, and why it can never claim more.
    ///
    /// Logic exposes region layout items only for the part of the arrangement currently in view, so
    /// `enumerateRegionItems` is scope-limited by construction. These two constants exist so the
    /// readers that DEPEND on that limitation name the same thing the inventory payload does —
    /// `midi.import_file` reported an empty region result as a definite failure while this file was
    /// already publishing `complete: false` on every read (#576).
    static let regionReadbackScope = "visible_arrange_area"
    static let regionReadbackLimitReason = "logic_ax_viewport_only"

    static func defaultGetRegions(runtime: AXLogicProElements.Runtime = .production) -> ChannelResult {
        let inventory = AXHelpers.deadlineSearch {
            enumerateRegionItems(runtime: runtime.stopping(when: { AXHelpers.walkStopped }), requiringCompleteTraversal: true)
        }
        if AXHelpers.requestDeadlineReached {
            return .error(HonestContract.encodeStateC(error: .operationTimeout,
                hint: "Time ran out while reading the arrangement.",
                extras: ["operation": "region.get_regions", "write_attempted": false]))
        }
        switch inventory {
        case .failure(let err):
            return .error(err.message)
        case .success(let result):
            let regions = result.regions.map { $0.info }
            // `complete` was hardcoded `false` on every successful read. Safe, but uninformative —
            // and it made every consumer fail closed forever, which is why `midi.import_file` could
            // not tell "no region" from "no region visible" (#576).
            //
            // It is now measured, and measured from the HEADERS rather than the regions: a track
            // carrying no regions produces no entry, so the highest observed `trackIndex` says
            // nothing about the tracks above it. The measured flat fixture exposed 21 headers while
            // the region layer stopped at 13. A collapsed stack can instead omit its descendants
            // from that rail, so visible header bounds also require readable, noncollapsed stack
            // state. Unknown stack state is not a flat-track observation.
            //
            // The headers are the VERTICAL axis only. A region at bar 33 lies far to the right of a
            // window whose every track header is visible, so the count of region items dropped for
            // being outside the window is required too — the first version of this rule checked only
            // the headers and would have called that arrangement completely read.
            let complete = result.coversWholePopulation
            return encodeResult(RegionInventoryPayload(
                regions: regions,
                complete: complete,
                scope: complete ? "whole_arrangement" : regionReadbackScope,
                reason: complete ? nil : regionReadbackLimitReason,
                returnedCount: regions.count,
                debug: RegionInventoryPayload.Debug(
                    layoutItems: result.layoutItemCount,
                    nonRegion: result.nonRegionCount,
                    trackHeaders: result.trackHeaderCount,
                    trackHeadersInViewport: result.trackHeadersWithinViewport
                )
            ))
        }
    }

    /// Result of region traversal. `regions` contains both the AX element
    /// (for read-back like AXSelected) and the parsed RegionInfo.
    struct RegionEnumerationResult {
        let regions: [(item: AXUIElement, info: RegionInfo)]
        let layoutItemCount: Int
        let nonRegionCount: Int
        /// Headers exposed by the rail, viewport or not. A collapsed stack can omit descendants.
        let trackHeaderCount: Int
        /// How many of those headers lie inside the window's visible bounds. This is the honest
        /// denominator for a completeness claim, and it is decidable WITHOUT the regions: a track
        /// carrying no regions produces no entry, so the highest observed `trackIndex` says nothing
        /// about the tracks above it.
        let trackHeadersWithinViewport: Int

        /// Region layout items outside the window, dropped unless keepingOutOfView is requested.
        ///
        /// This is the horizontal axis, and it is not implied by the header count: a region at bar 33
        /// sits far to the right of a window whose every track header is visible. An early version of
        /// this completeness rule checked only the headers and would have called that arrangement
        /// completely read — `testAccessibilityChannelAXBackedRegionsMarkViewportSubsetIncomplete`
        /// models exactly that shape and caught it.
        let regionItemsOutsideViewport: Int

        /// Exposed headers whose stack state is unreadable or whose descendants are collapsed.
        /// Computed from those same AX headers, never from cache counts or guessed metadata.
        let trackHeadersWithStackVisibilityGaps: Int
        var hasClosedStack = false

        /// #1692: layout items whose AXHelp read FAILED (not absent). Such an item may be a region,
        /// and it is dropped from `regions`, so a read with any of these is not a full population.
        var layoutItemsWithUnreadableHelp: Int = 0

        /// #1692: the layout-item walk or the track-rail read stopped on an AX read that failed (a
        /// child list or a role), so a region or a track row may be missing. Only a caller that asks for a complete walk sees
        /// this; the default best-effort walk cannot tell.
        var layoutTraversalIncomplete: Bool = false

        /// A header or region gave no place, or a region stands in no single row. Every region is still read,
        /// so a selection can be kept, but no row can be said to hold exactly these regions.
        var rowsUnresolved: Bool = false

        /// #1733: the window's visible frame, so a caller can require a region to be wholly in view.
        var visibleFrame: CGRect? = nil

        /// `coversWholeArrangement`, the layout-item walk read every child list and role, and every
        /// layout item was classified: the evidence duplicate's readback needs.
        var coversWholePopulation: Bool {
            coversWholeArrangement && !layoutTraversalIncomplete && !rowsUnresolved && layoutItemsWithUnreadableHelp == 0
        }

        /// Every header, region and help text in the tree read, wherever the window is scrolled, and no
        /// folded stack hides tracks. Measured on Logic 13.0: with 2 of 24 headers in the window, all 24 and
        /// all 21 regions were in the tree with their selection. For reads made with `keepingOutOfView`.
        var readsWholeTree: Bool {
            trackHeaderCount > 0 && trackHeadersWithStackVisibilityGaps == 0
                && !layoutTraversalIncomplete && layoutItemsWithUnreadableHelp == 0
        }

        /// Conditional coverage of the observed arrangement: every exposed header was in view,
        /// its stack visibility was readable/noncollapsed, and no found region was dropped.
        /// These local checks still do not establish hidden-track or virtualized-population coverage.
        ///
        /// Zero headers is NOT complete: with nothing to bound the claim there is nothing to have
        /// covered, and reporting completeness there would make an unreadable arrangement look
        /// exhaustively read.
        var coversWholeArrangement: Bool {
            trackHeaderCount > 0
                && trackHeadersWithinViewport == trackHeaderCount
                && regionItemsOutsideViewport == 0
                && trackHeadersWithStackVisibilityGaps == 0
        }
    }

    /// Lightweight error wrapper so `enumerateRegionItems` can carry the
    /// existing diagnostic strings through `Result` without forcing every
    /// caller to define a typed enum. `String` itself does not conform to
    /// `Error`, so this minimal wrapper is the smallest viable adapter.
    struct RegionEnumerationError: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    private static func isExplicitTrackContentDescription(_ description: String) -> Bool {
        AXLocalePolicy.trackContentExplicit.containsNormalized(description)
    }

    private static func isGenericContentDescription(_ description: String) -> Bool {
        AXLocalePolicy.trackContentGeneric.containsNormalized(description)
    }

    /// A complete child walk can still omit offscreen items. Only the focused Tracks
    /// workspace, paired with the observed header rail, can attest to both ends of
    /// both axes. Never borrow scrollbars from an editor or the Mixer.
    private static func wholeArrangePage(
        window: AXUIElement, content: AXUIElement, headers: [AXUIElement],
        regions: [(item: AXUIElement, info: RegionInfo)], runtime: AXLogicProElements.Runtime
    ) -> CGRect? {
        let ax = runtime.ax
        func parent(_ element: AXUIElement) -> AXUIElement? {
            AXHelpers.getAttribute(element, kAXParentAttribute as String, runtime: ax)
        }
        func bounds(_ element: AXUIElement) -> CGRect? {
            guard let rect = frame(of: element, runtime: ax), !rect.isEmpty,
                  rect.minX.isFinite, rect.maxX.isFinite, rect.minY.isFinite, rect.maxY.isFinite else { return nil }
            return rect
        }
        guard let first = headers.first, let rail = parent(first), let headerArea = parent(rail),
              let split = parent(headerArea), let workspace = parent(content),
              let owner = parent(workspace), CFEqual(owner, split), !CFEqual(headerArea, workspace),
              AXHelpers.getRole(workspace, runtime: ax) == kAXScrollAreaRole as String,
              AXLocalePolicy.trackContentExplicit.matches(AXHelpers.getDescription(content, runtime: ax)),
              case .success(let siblings) = AXHelpers.childrenResult(split, runtime: ax),
              siblings.filter({ CFEqual($0, workspace) }).count == 1,
              case .success(let children) = AXHelpers.childrenResult(workspace, runtime: ax),
              children.filter({ CFEqual($0, content) }).count == 1,
              let windowFrame = bounds(window), let headerFrame = bounds(headerArea),
              let viewport = bounds(workspace), windowFrame.contains(viewport),
              let contents = bounds(content), viewport.contains(contents) else { return nil }

        var axes = Set<String>()
        for child in children where !CFEqual(child, content) {
            guard let role = AXHelpers.getRole(child, runtime: ax) else { return nil }
            if role == kAXGroupRole as String {
                // The corner between the two scrollbars is an empty anonymous group.
                // A second content area or an unreadable subtree cannot be ignored.
                guard let filler = bounds(child), filler.minX >= contents.maxX else { return nil }
                switch AXHelpers.childrenResult(child, runtime: ax) {
                case .success(let items) where items.isEmpty: continue
                case .failure(let error) where error.isDefinitiveAbsence: continue
                default: return nil
                }
            }
            guard role == kAXScrollBarRole as String else { return nil }
            guard let area = parent(child), CFEqual(area, workspace),
                  let host: AXUIElement = AXHelpers.getAttribute(child, kAXWindowAttribute as String, runtime: ax),
                  CFEqual(host, window),
                  let axis: String = AXHelpers.getAttribute(child, kAXOrientationAttribute as String, runtime: ax),
                  axes.insert(axis).inserted,
                  let enabled: NSNumber = AXHelpers.getAttribute(child, kAXEnabledAttribute as String, runtime: ax),
                  enabled.doubleValue == 0,
                  let value: NSNumber = AXHelpers.getAttribute(child, kAXValueAttribute as String, runtime: ax),
                  value.doubleValue == 0 || value.doubleValue == 1 else { return nil }
        }
        guard axes == [kAXHorizontalOrientationValue as String, kAXVerticalOrientationValue as String] else { return nil }
        var rows: [CGRect] = []
        for header in headers {
            guard let row = bounds(header), headerFrame.contains(row), windowFrame.contains(row),
                  rows.last.map({ $0.maxY <= row.minY }) ?? true else { return nil }
            rows.append(row)
        }
        for region in regions {
            guard let rect = bounds(region.item), contents.contains(rect),
                  rows.indices.contains(region.info.trackIndex),
                  (rows[region.info.trackIndex].minY..<rows[region.info.trackIndex].maxY).contains(rect.midY)
            else { return nil }
        }
        guard AXLogicProElements.hiddenTrackViewRead(headers: headers, in: window, runtime: runtime)?.shown == true,
              let app = AXLogicProElements.appRoot(runtime: runtime),
              let focus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute as String, runtime: ax)
        else { return nil }
        if CFEqual(focus, content) || regions.contains(where: { CFEqual($0.item, focus) }) { return contents }
        // Without a selection Logic focuses the innermost Tracks group. Its
        // outer namesake can contain other panes and cannot authorize a repeat.
        // hiddenTrackViewRead already verified the split's ancestry to this window.
        guard let legendSplit = parent(split), let tracks = parent(legendSplit),
              AXHelpers.getRole(tracks, runtime: ax) == kAXGroupRole as String,
              CFEqual(tracks, focus) else { return nil }
        return contents
    }

    private static func frame(
        of element: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> CGRect? {
        guard let position = AXHelpers.getPosition(element, runtime: runtime),
              let size = AXHelpers.getSize(element, runtime: runtime) else {
            return nil
        }
        return CGRect(origin: position, size: size)
    }

    private static func isVisibleArrangeRegion(
        _ item: AXUIElement,
        within window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Bool {
        guard let windowFrame = frame(of: window, runtime: runtime),
              let itemFrame = frame(of: item, runtime: runtime),
              !windowFrame.isEmpty,
              !itemFrame.isEmpty else {
            return true
        }
        return itemFrame.intersects(windowFrame)
    }

    /// Whether a track header is inside the window's visible bounds.
    ///
    /// Deliberately NOT `isVisibleArrangeRegion`, which returns `true` when either frame is
    /// unreadable. That fail-OPEN is right when deciding whether to include a region it can see, and
    /// wrong here: an unreadable header would inflate a completeness claim, which is the direction
    /// that lets an absence be published as proof (#576).
    private static func headerIsWithinViewport(
        _ header: AXUIElement,
        within window: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> Bool {
        guard let windowFrame = frame(of: window, runtime: runtime),
              let headerFrame = frame(of: header, runtime: runtime),
              !windowFrame.isEmpty,
              !headerFrame.isEmpty else {
            return false
        }
        return headerFrame.intersects(windowFrame)
    }

    static func classifyRegionKind(name: String, help: String) -> String {
        let searchable = "\(name) \(help)".lowercased()
        if AXLocalePolicy.regionKindDrummer.containsAny(in: searchable) {
            return "drummer"
        }
        if AXLocalePolicy.regionKindMidi.containsAny(in: searchable) {
            return "midi"
        }
        if AXLocalePolicy.regionKindAudio.containsAny(in: searchable) {
            return "audio"
        }
        return "unknown"
    }

    static func isRegionHelp(_ help: String) -> Bool {
        AXLocalePolicy.regionHelpKeyword.containsAny(in: help) || parseRegionBars(from: help).0 > 0
    }

    /// A region name is editable. In particular an audio bounce can still be named "MIDI".
    static func observedRegionKind(_ info: RegionInfo) -> String {
        let help = info.rawHelp ?? ""
        let kind = classifyRegionKind(name: "", help: help)
        if kind == "unknown" {
            let (start, end) = parseRegionBars(from: help)
            if start > 0, end >= start, start == info.startBar, end == info.endBar { return info.kind }
        }
        return kind
    }

    private static func regionTrackKind(_ index: Int, headers: [AXUIElement], window: AXUIElement,
                                        runtime: AXLogicProElements.Runtime) -> String {
        guard headers.indices.contains(index) else { return "unknown" }
        let strip: AXUIElement
        switch AXLogicProElements.mixerAreaLookup(in: window, runtime: runtime) {
        case .found(let mixer):
            guard let binding = AXPluginTrackBinding.resolve(track: index, mixer: mixer, runtime: runtime),
                  CFEqual(binding.window, window), CFEqual(binding.header, headers[index]) else { return "unknown" }
            strip = binding.strip
        case .notFound:
            guard AXLogicProElements.selectedTrackIndices(runtime: runtime) == [index],
                  case .success(let name?) = AXValueExtractors.extractTrackNameResult(from: headers[index], runtime: runtime.ax),
                  let inspector = AXLogicProElements.inspectorChannelStrip(named: name, in: window,
                      settleAttempts: 1, runtime: runtime.ax) else { return "unknown" }
            strip = inspector
        case .childrenUnread: return "unknown"
        }
        switch AXLogicProElements.reading(fromSlotKinds: AXLogicProElements.slotKinds(in: strip, runtime: runtime.ax)) {
        case .instrumentFamily, .type(.softwareInstrument): return "midi"
        case .type(.audio): return "audio"
        default: return "unknown"
        }
    }

    /// Walk the arrange area's "Track Content" group, collect every
    /// AXLayoutItem region with parsed bar positions and its underlying AX
    /// element handle. Shared across `defaultGetRegions`,
    /// `selectedRegionInfo`, and `lastRegionInfo`.
    static func enumerateRegionItems(
        runtime: AXLogicProElements.Runtime = .production,
        requiringCompleteTraversal: Bool = false,
        requiringWholePage: Bool = false,
        keepingOutOfView: Bool = false,
        in boundWindow: AXUIElement? = nil
    ) -> Result<RegionEnumerationResult, RegionEnumerationError> {
        guard let window = boundWindow ?? AXLogicProElements.mainWindow(runtime: runtime) else {
            return .failure(RegionEnumerationError("Cannot locate Logic Pro main window"))
        }
        return trackContent(in: window, runtime: runtime).flatMap {
            enumerateRegionItems(
                in: window, content: $0, requiringCompleteTraversal: requiringCompleteTraversal,
                requiringWholePage: requiringWholePage, keepingOutOfView: keepingOutOfView, runtime: runtime
            )
        }
    }

    /// The Tracks area's own content group, the parent of every region element.
    static func trackContent(
        in window: AXUIElement, runtime: AXLogicProElements.Runtime
    ) -> Result<AXUIElement, RegionEnumerationError> {
        let read = AXHelpers.landmark(in: window, role: kAXGroupRole as String, maxDepth: 14, runtime: runtime.ax) { _, description in
            guard let description else { return .none }
            if isExplicitTrackContentDescription(description) { return .exact }
            if AXLogicProElements.isMixerLandmark(description) { return .foreign }
            return isGenericContentDescription(description) ? .possible : .none
        }
        guard !AXHelpers.walkStopped else {
            return .failure(RegionEnumerationError("Region inventory interrupted before it could be read"))
        }
        guard let content = read.element else {
            let detailed = read.descriptions.prefix(20).map { s -> String in
                let bytes = s.unicodeScalars.map { String(format: "U+%04X", $0.value) }.joined(separator: ",")
                return "'\(s)'(\(s.unicodeScalars.count)=\(bytes))"
            }.joined(separator: " | ")
            let covered = UndrawnTrackList.isHiddenByMixer(in: window, runtime: runtime) ? UndrawnTrackList.hint + " " : ""
            return .failure(RegionEnumerationError(
                covered + "Track Content group not found (scanned \(read.visited) AXGroups\(read.failure.map { "; an element answered AX status " + $0.diagnosticLabel } ?? ""); landmarks: \(detailed)). Recovery hint: ensure the Tracks arrange area is visible and not replaced by a modal, editor, or plugin window."
            ))
        }
        return .success(content)
    }

    /// An owner-bound observation must enumerate the exact workspace its uniqueness check retained.
    static func enumerateRegionItems(
        in window: AXUIElement, content: AXUIElement, requiringCompleteTraversal: Bool,
        requiringWholePage: Bool = false, keepingOutOfView: Bool = false,
        eventRows: EventListReadbackCollector.CensusRows? = nil, insideTables: Bool = false,
        runtime: AXLogicProElements.Runtime
    ) -> Result<RegionEnumerationResult, RegionEnumerationError> {
        // #1728 review: a population claim reads the rail with the status-preserving reader bound
        // to this window. The best-effort reader drops a row whose role read failed (a collapsed
        // stack header, say) and the stack check would then pass on the rows that survived.
        var railIncomplete = false
        let headers: [AXUIElement]
        if requiringCompleteTraversal {
            if case .read(let rows) = AXLogicProElements.allTrackHeadersVerifiedRead(
                in: window, runtime: runtime, eventRows: eventRows, insideTables: insideTables
            ) {
                headers = rows
            } else {
                railIncomplete = true
                headers = AXLogicProElements.allTrackHeaders(runtime: runtime)
            }
        } else {
            headers = AXLogicProElements.allTrackHeaders(runtime: runtime)
        }
        // The rail was searched in the whole window meanwhile; a content group that died of it is fetched again (LB-251).
        var content = content
        if !AXHelpers.answers(content, runtime: runtime.ax), case .success(let fresh) = trackContent(in: window, runtime: runtime) {
            content = fresh
        }
        var hasClosedStack = false
        let stackVisibilityGaps = headers.filter { header in
            let stack = AXValueExtractors.extractTrackStackState(from: header, runtime: runtime.ax)
            if stack.collapsed == true { hasClosedStack = true }
            if stack.isStackHeader == false { return false }
            return !(stack.isStackHeader == true && stack.collapsed == false)
        }.count
        let headerFrames = headers.map { frame(of: $0, runtime: runtime.ax) }
        let railResolved = !railIncomplete && headerFrames.allSatisfy {
            guard let rect = $0 else { return false }
            return rect.height > 0 && rect.minY.isFinite && rect.maxY.isFinite
        }

        // #1692: a population claim walks with every child-list and role read checked. A failed
        // read is not an absent subtree, so the walk then counts as incomplete.
        var layoutTraversalIncomplete = railIncomplete
        var rowsUnresolved = !railResolved
        let items: [AXUIElement]
        if requiringCompleteTraversal {
            switch AXHelpers.censusDescendantResult(
                of: content, role: "AXLayoutItem", maxDepth: 24, runtime: runtime.ax,
                requiresCompleteTraversal: true
            ) {
            case .success(let census): items = census.matches
            case .failure:
                layoutTraversalIncomplete = true
                items = AXHelpers.findAllDescendants(of: content, role: "AXLayoutItem", maxDepth: 10, runtime: runtime.ax)
            }
        } else {
            items = AXHelpers.findAllDescendants(of: content, role: "AXLayoutItem", maxDepth: 10, runtime: runtime.ax)
        }
        guard !AXHelpers.walkStopped else {
            return .failure(RegionEnumerationError("Region inventory interrupted before it could be read"))
        }
        var regions: [(item: AXUIElement, info: RegionInfo)] = []
        var trackKinds: [Int: String] = [:]
        var nonRegionCount = 0
        var regionItemsOutsideViewport = 0
        var layoutItemsWithUnreadableHelp = 0
        for item in items {
            if AXHelpers.walkStopped { break }
            let helpRead: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                item, kAXHelpAttribute, runtime: runtime.ax
            )
            if case .failure(let error) = helpRead, !error.isDefinitiveAbsence {
                layoutItemsWithUnreadableHelp += 1
                continue
            }
            // A population claim cannot classify a layout item with no AXHelp: it may be a region.
            if requiringCompleteTraversal, case .success(let text) = helpRead, (text ?? "").isEmpty {
                layoutItemsWithUnreadableHelp += 1
                continue
            }
            if requiringCompleteTraversal, case .failure = helpRead {
                layoutItemsWithUnreadableHelp += 1
                continue
            }
            let help = (try? helpRead.get()) ?? ""
            let isRegion = isRegionHelp(help)
            guard isRegion else { nonRegionCount += 1; continue }
            if !isVisibleArrangeRegion(item, within: window, runtime: runtime.ax) {
                regionItemsOutsideViewport += 1
                if !keepingOutOfView { continue }
            }

            let name = AXHelpers.getDescription(item, runtime: runtime.ax) ?? ""
            let (startBar, endBar) = parseRegionBars(from: help)

            var trackIndex = -1
            if railResolved, let rect = frame(of: item, runtime: runtime.ax), rect.height > 0 {
                let hits = headerFrames.indices.filter { index in
                    guard let row = headerFrames[index] else { return false }
                    return row.minY <= rect.midY && rect.midY < row.maxY
                }
                if hits.count == 1 { trackIndex = hits[0] }
            }
            if trackIndex < 0 { rowsUnresolved = true }

            let kind: String
            if startBar > 0, endBar >= startBar, classifyRegionKind(name: "", help: help) == "unknown" {
                if trackIndex >= 0, trackKinds[trackIndex] == nil {
                    trackKinds[trackIndex] = regionTrackKind(trackIndex, headers: headers, window: window, runtime: runtime)
                }
                kind = trackKinds[trackIndex] ?? "unknown"
            } else {
                kind = classifyRegionKind(name: name, help: help)
            }

            regions.append((
                item,
                RegionInfo(
                    name: name,
                    trackIndex: trackIndex,
                    startBar: startBar,
                    endBar: endBar,
                    kind: kind,
                    rawHelp: help
                )
            ))
        }
        let visibleFrame: CGRect?
        if requiringWholePage {
            guard requiringCompleteTraversal, !layoutTraversalIncomplete, !rowsUnresolved, nonRegionCount == 0,
                  let page = wholeArrangePage(window: window, content: content, headers: headers,
                                              regions: regions, runtime: runtime) else {
                return .failure(RegionEnumerationError("Cannot verify a complete, focused Tracks page"))
            }
            visibleFrame = page
        } else {
            visibleFrame = frame(of: window, runtime: runtime.ax)
        }
        guard !AXHelpers.walkStopped else {
            return .failure(RegionEnumerationError("Region inventory interrupted before it could be read"))
        }
        return .success(RegionEnumerationResult(
            regions: regions,
            layoutItemCount: items.count,
            nonRegionCount: nonRegionCount,
            trackHeaderCount: headers.count,
            trackHeadersWithinViewport: headers.filter {
                headerIsWithinViewport($0, within: window, runtime: runtime.ax)
            }.count,
            regionItemsOutsideViewport: regionItemsOutsideViewport,
            trackHeadersWithStackVisibilityGaps: stackVisibilityGaps, hasClosedStack: hasClosedStack,
            layoutItemsWithUnreadableHelp: layoutItemsWithUnreadableHelp,
            layoutTraversalIncomplete: layoutTraversalIncomplete, rowsUnresolved: rowsUnresolved,
            visibleFrame: visibleFrame
        ))
    }

    /// EVERY region Logic reports as selected, in enumeration order.
    ///
    /// `selectedRegionInfo` answers with the first one and that is not enough to verify a
    /// selection, because the write used to establish one is a toggle (see
    /// `defaultSelectLastRegion`) and leaves whatever else was selected alone.
    /// Asking "is the last region selected?" gets a yes while three others are also selected, and
    /// the operations that consume the selection then act on all four. The verifiable question is
    /// "is the selection exactly this one region?", and it needs the whole set.
    ///
    /// `nil` and `[]` are different answers and the callers depend on the difference: `nil` means the
    /// set is UNKNOWN, `[]` means it was read and is empty. The singular version below cannot tell
    /// those apart, which is the other half of why it is not enough.
    ///
    /// One unreadable `AXSelected` makes the whole set unknown, and that is the point rather than an
    /// inconvenience. Treating an unreadable attribute as "not selected" — which the first version of
    /// this function did — fails OPEN in exactly the shape this function exists to close: a region
    /// that stays selected because the clear missed it, and whose attribute happens to be unreadable,
    /// drops out of both the pre-read and the post-read, so an exact-set test sees the target alone
    /// and certifies a selection of two. A caller cannot demand "exactly this one region" from a set
    /// it could not finish reading. `-25205`/`-25212` are the exception: those mean the attribute is
    /// definitively absent, which is a real answer and reads as not selected.
    static func selectedRegionInfos(
        runtime: AXLogicProElements.Runtime = .production
    ) -> [RegionInfo]? {
        guard case .success(let result) = enumerateRegionItems(runtime: runtime) else {
            return nil
        }
        var selected: [RegionInfo] = []
        for entry in result.regions {
            let read: Result<NSNumber?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                entry.item, kAXSelectedAttribute, runtime: runtime.ax
            )
            switch read {
            case .success(.some(let flag)):
                if flag.boolValue { selected.append(entry.info) }
            case .success(.none):
                continue
            case .failure(let error) where error.isDefinitiveAbsence:
                continue
            case .failure:
                return nil
            }
        }
        return selected
    }

    /// Read the exact selected-region set together with the measured scope that bounded it.
    ///
    /// `selectedRegionInfos` predates scope-aware consumers and therefore cannot distinguish a
    /// complete single selection from one visible member of a larger offscreen selection. The
    /// Event List reader must preserve that distinction so it can refuse before collecting rows.
    static func selectedRegionObservation(
        runtime: AXLogicProElements.Runtime = .production
    ) -> SelectedRegionEventListReader.SelectionObservation? {
        guard case .success(let result) = enumerateRegionItems(runtime: runtime, requiringCompleteTraversal: true) else {
            return nil
        }
        return selectedRegionObservation(from: result, runtime: runtime.ax)
    }

    static func selectedRegionObservation(
        from result: RegionEnumerationResult,
        runtime: AXHelpers.Runtime
    ) -> SelectedRegionEventListReader.SelectionObservation? {
        selectedRegionEntries(from: result, runtime: runtime).map { entries in
            .init(scopeComplete: result.coversWholePopulation, selected: entries.map { $0.identity })
        }
    }

    // NSNumber also bridges numeric zero and one to Bool. Only an AX Boolean proves selection.
    static func regionSelectionFlag(_ item: AXUIElement, runtime: AXHelpers.Runtime) -> Bool? {
        let read: Result<NSNumber?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
            item, kAXSelectedAttribute, runtime: runtime
        )
        guard case .success(.some(let flag)) = read, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return nil }
        return flag.boolValue
    }

    /// The selected regions with the exact elements whose `AXSelected` read said so, from one read.
    static func selectedRegionEntries(
        from result: RegionEnumerationResult,
        runtime: AXHelpers.Runtime
    ) -> [(item: AXUIElement, identity: SelectedRegionEventListReader.RegionIdentity)]? {
        var selected: [(item: AXUIElement, identity: SelectedRegionEventListReader.RegionIdentity)] = []
        for entry in result.regions {
            guard let flag = regionSelectionFlag(entry.item, runtime: runtime) else { return nil }
            guard flag else { continue }
            selected.append((entry.item, .init(
                name: entry.info.name,
                trackIndex: entry.info.trackIndex,
                startBar: entry.info.startBar,
                endBar: entry.info.endBar,
                // The editable display name remains useful for inventory search,
                // but cannot supply the type of a selected MIDI target.
                kind: observedRegionKind(entry.info)
            )))
        }
        return selected
    }

    /// Currently selected region (AXLayoutItem with AXSelected=true) inside
    /// the arrange area. Returns nil when no AXLayoutItem reports
    /// `kAXSelectedAttribute = true`. Used by `region.move_to_playhead` for
    /// pre/post startBar diff.
    ///
    /// Answers with the FIRST such region and cannot say how many there are; see
    /// `selectedRegionInfos` for why that is not enough to verify a selection.
    static func selectedRegionInfo(
        runtime: AXLogicProElements.Runtime = .production
    ) -> RegionInfo? {
        guard case .success(let result) = enumerateRegionItems(runtime: runtime) else {
            return nil
        }
        for entry in result.regions {
            if let value: AnyObject = AXHelpers.getAttribute(entry.item, kAXSelectedAttribute, runtime: runtime.ax),
               let n = value as? NSNumber, n.boolValue {
                return entry.info
            }
        }
        return nil
    }

    /// Right-most / latest region. "Last" = the entry with the largest
    /// `startBar`; ties broken by larger `trackIndex`. Used by
    /// `region.select_last` post-state verification.
    /// The last region AND the element that carries it, by the same rule `lastRegionInfo` uses.
    ///
    /// #767 — `defaultSelectLastRegion` verified its work with `lastRegionInfo`, which sorts by
    /// `startBar` then `trackIndex`, while SELECTING with an AppleScript that walked
    /// `entire contents` and picked the largest screen coordinates. Two rules for "last" in one
    /// function: the check was right and the action was not, so the check could only ever report
    /// that the action had missed.
    static func lastRegionItem(
        runtime: AXLogicProElements.Runtime = .production
    ) -> (item: AXUIElement, info: RegionInfo, coversWholeArrangement: Bool)? {
        guard case .success(let result) = enumerateRegionItems(runtime: runtime),
              !result.regions.isEmpty else {
            return nil
        }
        // The enumeration knows whether it saw the whole arrangement, and a caller that says "the
        // last region" is making a claim over exactly that scope. Carrying the flag out with the
        // element is what lets the answer say which of the two things it means.
        guard let last = result.regions.sorted(by: { a, b in
            if a.info.startBar != b.info.startBar { return a.info.startBar < b.info.startBar }
            return a.info.trackIndex < b.info.trackIndex
        }).last else { return nil }
        return (last.item, last.info, result.coversWholeArrangement)
    }

    static func lastRegionInfo(
        runtime: AXLogicProElements.Runtime = .production
    ) -> RegionInfo? {
        guard case .success(let result) = enumerateRegionItems(runtime: runtime),
              !result.regions.isEmpty else {
            return nil
        }
        let sorted = result.regions.map { $0.info }.sorted { a, b in
            if a.startBar != b.startBar { return a.startBar < b.startBar }
            return a.trackIndex < b.trackIndex
        }
        return sorted.last
    }

    /// Parse the integer bar from `TransportState.position`
    /// ("Bar.Beat.Division.Tick"). Returns nil when the transport bar is not
    /// reachable or the position string can't be parsed.
    static func currentPlayheadBar(
        runtime: AXLogicProElements.Runtime = .production
    ) -> Int? {
        guard let transport = AXLogicProElements.getTransportBar(runtime: runtime) else {
            return nil
        }
        let state = AXValueExtractors.extractTransportState(from: transport, runtime: runtime.ax)
        let head = state.position.split(separator: ".").first.map(String.init) ?? ""
        return Int(head)
    }

    /// Extract (startBar, endBar) from Logic's localized region help text.
    /// Returns (-1, -1) if no pattern matches — callers should inspect rawHelp.
    ///
    /// Internal rather than private so the locale patterns can be pinned directly against the
    /// strings Logic emits. It is a pure function of its argument; the alternative was asserting
    /// bar numbers through a live enumeration, which cannot distinguish "the pattern is wrong"
    /// from "the region moved".
    static func parseRegionBars(from help: String) -> (Int, Int) {
        #if DEBUG
        LanguageTrace.parses("regionBars", help)
        #endif
        // One row, ten locales, `AXLocalePolicy.regionBarsSentence`. What stood here was four
        // hand-written regexes -- Korean, English, Japanese, German -- each added the day somebody
        // hit its absence, and each independently working out that `%@` expands to a number AND a
        // unit (`128 bars`, `1 마디 `, `2 小節 `, and a German unit inflected by the number,
        // `1 Takt ` beside `2 Takte `). Apple ships the sentence they are all instances of.
        //
        // Recognising a region and failing to read its bars is not a silent gap: the enumeration
        // returns `startBar: -1, endBar: -1`. Downstream is fail-closed -- `move_to_playhead`
        // refuses a readback with `startBar <= 0` -- but a caller reading the enumeration gets
        // numbers that are not positions, which is why a missing language mattered.
        let patterns = AXLocalePolicy.regionBarsPatterns()
        for pat in patterns {
            guard let rx = try? NSRegularExpression(pattern: pat, options: [.dotMatchesLineSeparators]) else { continue }
            let range = NSRange(help.startIndex..., in: help)
            guard let m = rx.firstMatch(in: help, range: range), m.numberOfRanges >= 3 else { continue }
            guard let r1 = Range(m.range(at: 1), in: help),
                  let r2 = Range(m.range(at: 2), in: help),
                  let s = Int(help[r1]), let e = Int(help[r2]) else { continue }
            return (s, e)
        }
        return (-1, -1)
    }

    // MARK: - Region repositioning

    /// Move the currently selected region to the playhead position via the
    /// `편집 → 이동 → 재생헤드로` menu (Edit → Move → To Playhead).
    ///
    /// State A path (v3.1.3): pre-snapshot the selected region's startBar via
    /// direct AX, run the menu click, settle, then re-read the same region's
    /// startBar AND the transport playhead bar. If post.startBar matches the
    /// playhead bar (±1 tolerance) → State A `verified:true`. If pre==post
    /// (no movement) or post≠playhead → State B `readback_mismatch`. If we
    /// can't read a selected region pre/post → State B `readback_unavailable`.
    static func defaultMoveSelectedRegionToPlayhead(
        runtime: AXLogicProElements.Runtime = .production,
        executeScript: @Sendable (String) async -> ChannelResult = { await AppleScriptChannel.executeAppleScript($0) },
        settle: @Sendable () async -> Void = { try? await Task.sleep(nanoseconds: 350_000_000) }
    ) async -> ChannelResult {
        // Pre-state: snapshot the currently selected region (may be nil if
        // nothing is selected or the AX surface is unreadable).
        // THE SELECTION, not the first thing in it. Logic's `Move to Playhead` acts on everything
        // selected, while `selectedRegionInfo` returns the first region carrying `AXSelected` — so
        // with two selected this verifier compared one of them against itself, the envelope named
        // that one, and nothing said a second had been moved. #774, and the same root cause #767
        // fixed for `region.select_last`.
        //
        // Verifying a multi-region move is a bigger question than this readback answers: it would
        // have to corroborate every region's landing, and a partial landing has no honest State A.
        // So the set is READ here and a selection that is not exactly one is refused below, before
        // the menu is driven. Refusing is not the same as pretending, and it is what lets a caller
        // tell "this operation cannot verify what you asked" from "it worked".
        let preSelection = selectedRegionInfos(runtime: runtime)
        let pre = preSelection?.count == 1 ? preSelection?.first : nil
        if let selection = preSelection, selection.count > 1 {
            return .error(HonestContract.encodeStateC(
                error: .unsupportedState,
                hint: "A multi-region move cannot be certified by this verifier; "
                    + "this MCP request terminated before any write.",
                extras: [
                    "operation": "region.move_to_playhead",
                    "selected_count": selection.count,
                    "selected_names": selection.map(\.name),
                    "write_attempted": false,
                    "safe_to_retry": false,
                    "terminal": true,
                    "terminal_scope": "mcp_request_only",
                    "human_intervention_required": false,
                    "human_intervention_requests": 0,
                    "human_dependent_transitions": 0,
                ]
            ))
        }

        let logicProAppleScript = LogicProTarget.appleScriptTarget()
        // #519: bar/item/leaf names come from AXLocalePolicy's LabelSets (Edit/Move/To
        // Playhead) instead of a hard-coded EN/KO literal pair — see AppleScriptMenuResolution.
        let editBarResolution = AppleScriptMenuResolution.menuBarItem(
            AXLocalePolicy.editMenuBar,
            variableName: "editBarName",
            notFoundError: "EDIT_MENU_BAR_NOT_FOUND"
        )
        let moveMenuItemResolution = AppleScriptMenuResolution.menuItem(
            AXLocalePolicy.moveMenuItem,
            under: "menu bar item editBarName of menu bar 1",
            variableName: "moveItemName",
            notFoundError: "MOVE_MENU_ITEM_NOT_FOUND"
        )
        let toPlayheadMenuItemResolution = AppleScriptMenuResolution.menuItem(
            AXLocalePolicy.toPlayheadMenuItem,
            under: "menu item moveItemName of menu 1 of menu bar item editBarName of menu bar 1",
            variableName: "toPlayheadItemName",
            notFoundError: "TO_PLAYHEAD_MENU_ITEM_NOT_FOUND"
        )
        let script = """
        \(logicProAppleScript.activateByBundleID)
        delay 0.1
        tell application "System Events"
            tell \(logicProAppleScript.systemEventsProcessTarget)
                try
                    \(editBarResolution)
                    \(moveMenuItemResolution)
                    \(toPlayheadMenuItemResolution)
                    click menu item toPlayheadItemName of menu 1 of menu item moveItemName of menu 1 of menu bar item editBarName of menu bar 1
                on error errMsg
                    return "MENU_ERROR: " & errMsg
                end try
            end tell
        end tell
        return "OK"
        """
        let result = await executeScript(script)
        switch result {
        case .success(let output):
            if output.hasPrefix("MENU_ERROR") {
                return .error(HonestContract.encodeStateC(
                    error: .axWriteFailed,
                    hint: "region.move_to_playhead menu click failed: \(output)"
                ))
            }
            // Settle window so Logic's AX tree updates before we re-read.
            await settle()

            // Read as a SET on the way out too: the menu can leave a different number selected
            // than it started with, and a post-read that silently took the first would hide that.
            let postSelection = selectedRegionInfos(runtime: runtime)
            let post = postSelection?.count == 1 ? postSelection?.first : nil
            let playheadBar = currentPlayheadBar(runtime: runtime)

            // Without a pre-state we can't diff. State B readback_unavailable.
            guard let pre = pre else {
                return .success(HonestContract.encodeStateB(
                    reason: .readbackUnavailable,
                    extras: [
                        "via": "applescript_menu",
                        "note": "no selected region pre-state",
                        "post_start_bar": post?.startBar ?? -1,
                        "playhead_bar": playheadBar ?? -1
                    ]
                ))
            }

            // Post readback unavailable (region disappeared / parser miss).
            guard let post = post, post.startBar > 0 else {
                return .success(HonestContract.encodeStateB(
                    reason: .readbackUnavailable,
                    extras: [
                        "via": "applescript_menu",
                        "pre_start_bar": pre.startBar,
                        "playhead_bar": playheadBar ?? -1,
                        "note": "post startBar not readable"
                    ]
                ))
            }

            let extrasBase: [String: Any] = [
                "via": "applescript_menu",
                "region_name": pre.name,
                "post_region_name": post.name,
                "pre_track_index": pre.trackIndex,
                "post_track_index": post.trackIndex,
                "pre_start_bar": pre.startBar,
                "post_start_bar": post.startBar,
                "playhead_bar": playheadBar ?? NSNull()
            ]

            // The pre- and post-reads both ask Logic for "the selected region", and nothing forces
            // that to be the SAME region across the menu click. Without this, a selection that
            // drifted mid-click could certify State A on a region the caller never asked about,
            // purely because it happens to sit on the playhead. `startBar` cannot serve as the
            // identity here — it is the property this operation exists to change.
            //
            // A `trackIndex` of -1 is the enumeration saying it could not place the region against
            // a track header, so it is a readback gap and not a match.
            let sameRegion = post.name == pre.name
                && pre.trackIndex >= 0
                && post.trackIndex == pre.trackIndex
            guard sameRegion else {
                return .success(HonestContract.encodeStateB(
                    reason: .readbackMismatch,
                    extras: extrasBase.merging([
                        "note": "the region selected after the move is not the one selected before it"
                    ]) { _, new in new }
                ))
            }

            // Verified: the SAME region's startBar landed on the playhead bar (±1 tolerance
            // for snap rounding). State A.
            if let head = playheadBar, abs(post.startBar - head) <= 1 {
                var extras = extrasBase
                extras["requested"] = head
                extras["observed"] = post.startBar
                return .success(HonestContract.encodeStateA(extras: extras))
            }

            // Position changed but didn't match playhead — Logic moved it
            // somewhere unexpected (snap behaviour / wrong target).
            if pre.startBar != post.startBar {
                return .success(HonestContract.encodeStateB(
                    reason: .readbackMismatch,
                    extras: extrasBase
                ))
            }

            // pre == post → menu was a no-op (asked to move, nothing moved).
            return .success(HonestContract.encodeStateB(
                reason: .readbackMismatch,
                extras: extrasBase.merging(["note": "no position change"]) { _, new in new }
            ))
        case .error(let msg), .notSent(let msg):
            return .error(HonestContract.encodeStateC(
                error: .axWriteFailed,
                hint: "region.move_to_playhead failed: \(msg)"
            ))
        }
    }
    /// Put Logic's selection on exactly one region: the last one in the arrange area.
    ///
    /// "Last" is the greatest start bar, ties broken by the greater track index — the ordering
    /// `lastRegionInfo` has always used. It is NOT "most recently created", which this comment
    /// claimed for two years while the code sorted by timeline position; a region dragged to the
    /// end of the song is the last one here however old it is.
    ///
    /// ## Why this is a composition and not a write
    ///
    /// No single actuator on this surface replaces a selection. Measured on Logic 12.3, ko-KR,
    /// 2026-09-04, against a project with two regions:
    ///
    ///   * `AXSelected = true` is settable, returns `.success`, and is a TOGGLE. Writing `true`
    ///     to the same region three times from an empty selection gives selected, DESELECTED,
    ///     selected. A setter would leave it selected. This is why the repository's older note
    ///     that the write "adds to the selection" is not quite the fact: adding is what a toggle
    ///     looks like when the target happened to be off, and it is also why an earlier harness
    ///     that wrote FALSE on every other region ended with eighteen selected and the target not.
    ///   * `AXPress` never selects. Two selected → zero; zero → zero; `.success` both times.
    ///   * the enclosing `AXLayoutArea` publishes `AXSelectedChildren` as NOT settable.
    ///
    /// So the selection is emptied first, using Logic's own `Deselect All`, and the toggle then
    /// runs against a known-empty selection — which is the one pre-state where a toggle and a
    /// setter agree. Measured in that order: 2 selected → Deselect All → 0 → write → exactly 1,
    /// and it is the target. Driven live three times in a row against an already-correct
    /// selection it stayed State A with a count of 1, which a toggle without the clear could not
    /// do. The menu item is addressed by its locale-free
    /// `AXIdentifier` (`deselectAll:`, unique among the Edit menu's 151 items), so this adds no new
    /// localized label to maintain.
    ///
    /// ## What the verdict rests on
    ///
    /// The emptied selection is READ back, not assumed, so the transition 0 → 1 is observed rather
    /// than inferred. That is what separates this from a no-op: without a known pre-state, calling
    /// this on an already-selected target is indistinguishable from doing nothing, and reporting
    /// State A for it would be exactly the `noop_unobservable` case the contract exists to name.
    /// State A therefore requires the post-state to be a set of exactly one region whose identity
    /// matches the target. Anything else is State B carrying the observed count.
    ///
    /// ## Limit
    ///
    /// `enumerateRegionItems` drops regions outside the visible arrange area, so "last" can mean
    /// the last region Logic is currently SHOWING. The enumeration knows which case it is —
    /// `coversWholeArrangement` is true only when every track header is in the viewport and no
    /// region item was dropped — and the envelope reports it as `whole_arrangement` or
    /// `visible_arrange_area` accordingly, rather than leaving the caller to assume the stronger
    /// one. When the scope is the narrower one, a region scrolled out of view does not participate
    /// in the ordering; closing that needs a way to enumerate the whole timeline, which this
    /// surface does not offer.
    static func defaultSelectLastRegion(
        runtime: AXLogicProElements.Runtime = .production,
        selectRegion: (@Sendable (AXUIElement, AXLogicProElements.Runtime) -> Bool)? = nil,
        deselectAll: (@Sendable (AXLogicProElements.Runtime) -> Bool)? = nil,
        settle: @Sendable () async -> Void = { try? await Task.sleep(nanoseconds: 350_000_000) }
    ) async -> ChannelResult {
        // #767 — this used to drive an AppleScript that walked `entire contents` and picked the
        // largest screen coordinates. Two defects, either sufficient:
        //
        //   * `entire contents` returns an EMPTY list, without raising, for every one of the ten applications it was tried on — Logic plus nine others, each of which has direct children on
        //     this host — measured 2026-09-04 at 0 against 464 by a manual descent of the same
        //     window. Ten is what was tried, not a claim about every installed application. The
        //     filter therefore ran over nothing and the handler reported NO_REGION for a project
        //     that had regions.
        //   * the filter was `20 < w < 2000 and 20 < h < 200`, which every TRACK HEADER satisfies.
        //     Measured on one window: 4 candidates, 3 of them headers. Picking the greatest Y then
        //     X landed on the region by a pixel of luck, and a project whose bottom track carries
        //     no region would have selected a header and called it the last region.
        //
        // The rule was already here and already right — `lastRegionInfo` sorts by `startBar` then
        // `trackIndex`, and this function used it to VERIFY a selection made by a different rule.
        // The check was correct and the action was not, so the check could only ever report that
        // the action had missed. Both now come from the same enumeration.
        guard let target = lastRegionItem(runtime: runtime) else {
            return .error(HonestContract.encodeStateC(
                error: .elementNotFound,
                hint: "region.select_last: no region found in the visible arrange area"
            ))
        }

        let clearSelection = deselectAll ?? { runtime in
            guard let item = AXLogicProElements.menuItem(
                identifier: Self.deselectAllMenuIdentifier,
                inMenuBar: AXLocalePolicy.editMenuBar,
                runtime: runtime
            ) else { return false }
            // #606's gate: pressing a DISABLED menu item reports success and does nothing, so an
            // unreadable `AXEnabled` is refused for the same reason a false one is.
            let enabled: Bool? = AXHelpers.getAttribute(
                item, kAXEnabledAttribute as String, runtime: runtime.ax
            )
            guard enabled == true else { return false }
            return AXHelpers.performAction(item, kAXPressAction, runtime: runtime.ax)
        }
        let writeSelected = selectRegion ?? { element, runtime in
            AXHelpers.setAttribute(element, kAXSelectedAttribute, kCFBooleanTrue, runtime: runtime.ax)
        }

        // The actuator's answer is not the pre-state; the readback is. A `Deselect All` that
        // reports failure over an already-empty selection has still left the selection empty, and
        // one that reports success without emptying it has not. Its answer is carried in the
        // envelope for diagnosis only — the first live run of this code failed here because the
        // menu descent stopped one level short, and the gate refused rather than answering wrong.
        let deselectReported = clearSelection(runtime)
        await settle()
        guard let cleared = selectedRegionInfos(runtime: runtime) else {
            return .success(HonestContract.encodeStateB(
                reason: .readbackUnavailable,
                extras: [
                    "via": "deselect-all+ax-selected",
                    "note": "could not read the selection after Deselect All"
                ]
            ))
        }
        guard cleared.isEmpty else {
            // Without an empty pre-state the add-write cannot be distinguished from a no-op.
            return .success(HonestContract.encodeStateB(
                reason: .noopUnobservable,
                extras: [
                    "via": "deselect-all+ax-selected",
                    "selected_before_count": cleared.count,
                    "deselect_reported": deselectReported,
                    "note": "Deselect All did not empty the selection, so a write that only "
                        + "TOGGLES cannot be shown to have established this selection"
                ]
            ))
        }

        let writeReportedFailure = !writeSelected(target.item, runtime)
        await settle()

        let expected = target.info
        guard let selected = selectedRegionInfos(runtime: runtime) else {
            return .success(HonestContract.encodeStateB(
                reason: .readbackUnavailable,
                extras: [
                    "via": "deselect-all+ax-selected",
                    "expected_name": expected.name,
                    "expected_start_bar": expected.startBar,
                    "note": "could not read the selection after the write"
                ]
            ))
        }

        // The write said no and the selection is still empty. Those agree, and they agree on a real
        // failure, so the contract fails closed rather than reporting an unreadable state.
        if selected.isEmpty, writeReportedFailure {
            return .error(HonestContract.encodeStateC(
                error: .axWriteFailed,
                hint: "region.select_last: the target region's AXSelected attribute could not be "
                    + "written and nothing is selected; no fallback was attempted"
            ))
        }

        // The target was chosen BEFORE the clear and two settle windows. If the arrangement moved
        // in between, the region that is last now is not the one this acted on, and matching the
        // post-state against a stale `expected` would certify the stale answer. Re-deriving costs
        // one enumeration and is the difference between "this is the last region" and "this was the
        // last region when I looked".
        let lastNow = lastRegionItem(runtime: runtime)
        let targetIsStillLast = lastNow.map {
            $0.info.name == expected.name && $0.info.startBar == expected.startBar
                && $0.info.trackIndex == expected.trackIndex
        } ?? false
        // The FRESH coverage, not the one from three reads ago. Taking `.info` and dropping the
        // rest threw away the only thing that could say the second enumeration had stopped seeing
        // the whole arrangement: a region appearing outside the viewport during the settles leaves
        // the target still matching by name and bar, so `targetIsStillLast` stays true while the
        // answer has quietly narrowed. Reporting the first read's flag then claims
        // `whole_arrangement` for a read that no longer covered it.
        let coversNow = lastNow?.coversWholeArrangement ?? target.coversWholeArrangement

        var extras: [String: Any] = [
            "via": "deselect-all+ax-selected",
            "write_reported_success": !writeReportedFailure,
            "target_is_still_last": targetIsStillLast,
            "expected_name": expected.name,
            "expected_start_bar": expected.startBar,
            "expected_track_index": expected.trackIndex,
            "selected_count": selected.count,
            "scope": coversNow ? "whole_arrangement" : Self.regionReadbackScope
        ]
        if !coversNow {
            // "The last region Logic is showing" and "the last region" are different claims, and
            // only the enumeration can say which one this is.
            extras["scope_reason"] = Self.regionReadbackLimitReason
        }
        if let only = selected.first {
            extras["selected_name"] = only.name
            extras["selected_start_bar"] = only.startBar
            extras["selected_track_index"] = only.trackIndex
        }

        // State A is the whole selection being this one region, established BY THIS CALL, and still
        // the last region when the verdict is given. Three conditions, because dropping any one of
        // them certifies something that was not shown:
        //
        //   * the set, because "the target is among the selected" is not a claim a consumer of the
        //     selection can act on;
        //   * the re-derived last, because the target was chosen three reads ago.
        //
        // The write's own answer is NOT one of them, and that is a correction to an earlier cut of
        // this function. Requiring it looked like it closed a race — a target something ELSE
        // selected between the empty readback and the verdict satisfies the set test while this
        // call established nothing. It does not: a `true` return excludes that actor no better than
        // a `false` one, because on this surface the return code is uninformative in both
        // directions. What it does do is refuse a real success whenever the write lands and reports
        // that it did not, which is a shape measured on this very surface. Authorship is not
        // establishable here, so the verdict is about the STATE and the write's answer is carried
        // as `write_reported_success` for a caller who wants to see the two disagree.
        if selected.count == 1,
           targetIsStillLast,
           let only = selected.first,
           only.name == expected.name,
           only.startBar == expected.startBar,
           only.trackIndex == expected.trackIndex {
            return .success(HonestContract.encodeStateA(extras: extras))
        }

        return .success(HonestContract.encodeStateB(
            reason: .readbackMismatch,
            extras: extras
        ))
    }

    /// Logic's `Edit > Select > Deselect All`, addressed by the AppKit selector Logic wires the item
    /// to rather than by its title.
    ///
    /// A selector is not a translated string, so this SHOULD hold across locales — but "should" is
    /// the honest word: it was measured on one host, one build and one locale (ko-KR, 12.3, 6674),
    /// and the record that carries the measurement says exactly that in its limits. The lookup does
    /// not rely on the guess: it refuses when the identifier is absent, and refuses again when more
    /// than one item in the bounded region carries it, so a build where this assumption is wrong
    /// produces a refusal rather than a press on the wrong item.
    private static let deselectAllMenuIdentifier = "deselectAll:"

}
