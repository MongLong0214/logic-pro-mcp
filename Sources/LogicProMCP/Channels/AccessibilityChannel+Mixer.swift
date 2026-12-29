import ApplicationServices
import AppKit
import Foundation

/// Mixer surface: channel-strip state reads and volume/pan writes.
extension AccessibilityChannel {
    // MARK: - Mixer

    /// #982: a Mixer whose children did not read has strips nobody saw. Reporting it as an empty
    /// strip list, or an index as out of range, would state an absence that was never observed.
    static let mixerChildrenUnreadMessage =
        "Automatic Mixer read terminated because its channel strips could not be read; they are unknown, not absent."
    /// The same for one strip's insert chain, carried in `plugins_read_error`.
    static let stripChildrenUnreadMessage = "the strip's children did not read"
    /// The children read, but the inserts could not be put in screen order or told apart from the
    /// instrument slot, so no list is published rather than a wrong one.
    static let stripInsertsUnclassifiedMessage =
        "the strip's insert slots could not be told apart from its instrument slot or put in screen order"

    static func defaultGetMixerState(runtime: AXLogicProElements.Runtime = .production) -> ChannelResult {
        let lookup = AXLogicProElements.mixerAreaLookup(runtime: runtime)
        guard let mixer = lookup.mixer else {
            return .error(lookup.childrenUnread ? mixerChildrenUnreadMessage : "Cannot locate mixer — is it visible?")
        }
        guard let enumeration = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: mixer, runtime: runtime.ax) else {
            return .error(mixerChildrenUnreadMessage)
        }
        let strips = enumeration.strips
        guard let states = readChannelStrips(from: strips, runtime: runtime, stoppingWhen: { false }) else {
            return .error(mixerChildrenUnreadMessage)
        }
        return encodeResult(states.map(\.withRowLevels))
    }

    @TaskLocal static var pollMixerOwner: RailDocument?

    /// Typed poll transport retains the same native extraction's physical observations.
    static func defaultGetMixerStates(
        runtime: AXLogicProElements.Runtime, stoppingWhen stop: () -> Bool
    ) -> (states: [ChannelStripState]?, yielded: Bool) {
        enum PollYield: Error { case requested }
        if stop() { return (nil, true) }
        let window: AXUIElement
        if let owner = pollMixerOwner {
            guard case .found(let front) = AXLogicProElements.pollWindow(runtime: runtime),
                  owner.owns(front),
                  case .success(let document) = AXLogicProElements.projectPickerDocumentRead(front, runtime: runtime),
                  document == owner.rawDocument else { return (nil, false) }
            window = front
        } else {
            guard case .found(let front) = AXLogicProElements.arrangeWindowRead(runtime: runtime)
            else { return (nil, false) }
            window = front
        }
        let lookup: AXLogicProElements.MixerAreaLookup
        do {
            let shallow = try AXLogicProElements.shallowOwnedMixerPopulationAreaBinding(
                in: window, runtime: runtime, checking: {
                    if stop() { throw PollYield.requested }
                }
            )
            if let shallow {
                lookup = .found(shallow.mixer)
            } else {
                lookup = try AXLogicProElements.mixerPopulationAreaLookup(
                    in: window, runtime: runtime, checking: {
                        if stop() { throw PollYield.requested }
                    }
                ).lookup
            }
        } catch PollYield.requested {
            return (nil, true)
        } catch {
            return (nil, false)
        }
        guard case .found(let mixer) = lookup,
              let enumeration = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: mixer, runtime: runtime.ax)
        else { return (nil, false) }
        let states = readChannelStrips(
            from: enumeration.strips, runtime: runtime, window: window, mixer: mixer,
            sharingHelpWithinBoundStripRead: true, stoppingWhen: stop
        )
        if let owner = pollMixerOwner {
            guard case .success(let end) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime),
                  end == owner.rawDocument else { return (nil, false) }
        }
        return (states, stop())
    }

    // One synchronous extraction only. Keep native failures for every classifier.
    // AX batches attributes of one element, never attributes across siblings.
    private final class RoutingStripRead: @unchecked Sendable {
        typealias Reading = Result<AnyObject?, AXHelpers.AXStatusError>
        let base: AXHelpers.Runtime
        private let keys = [kAXRoleAttribute, kAXDescriptionAttribute, kAXChildrenAttribute,
                            kAXValueAttribute, kAXTitleAttribute] as [String]
        private var samples: [(AXUIElement, [Reading])] = []

        init(_ base: AXHelpers.Runtime) { self.base = base }

        private func read(_ element: AXUIElement, _ key: String) -> Reading {
            guard let index = keys.firstIndex(of: key) else {
                return AXHelpers.getAttributeResult(element, key, runtime: base)
            }
            if let row = samples.first(where: { CFEqual(element, $0.0) }) { return row.1[index] }
            let row = AXHelpers.getNonHelpAttributes(element, keys, runtime: base, permittingRead: {
                (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil
            })
            samples.append((element, row))
            return row[index]
        }

        func runtime() -> AXHelpers.Runtime {
            let children: @Sendable (AXUIElement) -> Result<[AXUIElement], AXHelpers.AXStatusError> = { element in
                self.read(element, kAXChildrenAttribute as String).flatMap {
                    AXHelpers.projectChildrenStatus(.success, $0)
                }
            }
            return .init(axApp: base.axApp, attributeValue: { try? self.read($0, $1).get() },
                attributeIsSettable: base.attributeIsSettable, setAttributeValue: base.setAttributeValue,
                children: { (try? children($0).get()) ?? [] }, performAction: base.performAction,
                childCount: base.childCount, actionNames: base.actionNames, actionNamesResult: base.actionNamesResult,
                childrenResult: children, attributeValueResult: { self.read($0, $1) },
                performActionResult: base.performActionResult, elementAtPosition: base.elementAtPosition,
                helpReadsAreGuarded: true)
        }
    }

    /// The full and request-owned readers share extraction from an already-bound population.
    static func readChannelStrips(
        from strips: [AXUIElement], runtime: AXLogicProElements.Runtime,
        window: AXUIElement? = nil, mixer: AXUIElement? = nil,
        readingPlugins: Bool = true, readingRouting: Bool = true,
        readingScalarHelp: Bool = true, sharingHelpWithinBoundStripRead: Bool = false, namesOnly: Bool = false,
        batchingRouting: Bool = false, stoppingWhen stop: () -> Bool
    ) -> [ChannelStripState]? {
        var channelStrips: [ChannelStripState] = []
        let document: String?
        if let window, case .success(.some(let observed)) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime),
           let url = URL(string: observed), url.isFileURL, url.path.hasPrefix("/"),
           url.host == nil || url.host == "" || url.host == "localhost" {
            document = observed
        } else { document = nil }

        for (index, strip) in strips.enumerated() {
            if stop() { return nil }
            if namesOnly {
                var state = ChannelStripState(trackIndex: index, levelDB: nil, pan: 0)
                if let window, let mixer, let document {
                    state.physicalBinding = .init(window: window, mixer: mixer, strip: strip, document: document)
                }
                readStripName(of: strip, into: &state, runtime: runtime, batching: true)
                channelStrips.append(state)
                continue
            }
            let ownsAcquisition = (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil
            // A poller's strip came from this exact window/Mixer population, and is read-only.
            // Freeze only its raw Help statuses for this one strip extraction so independent
            // classifiers do not repeat the same focus-moving native read. The next strip and
            // next poll get new samples; callers without the bound-poll signal retain the owned
            // acquisition requirement.
            let readOnlyBound = sharingHelpWithinBoundStripRead && window != nil && mixer != nil
            let samples = ownsAcquisition || readOnlyBound
                ? AXHelpers.StripHelpSamples(permitsReadOnlyBoundExtraction: readOnlyBound) : nil
            let batched = batchingRouting && readingRouting && ownsAcquisition && runtime.ax.attributeValuesResult != nil
                ? AXLogicProElements.Runtime(logicProPID: runtime.logicProPID, ax: RoutingStripRead(runtime.ax).runtime()) : nil
            let state = AXHelpers.StripHelpSamples.$current.withValue(samples) { [runtime = batched ?? runtime] in
                var panMode: PanModeObservation? = nil
                func readScalars() -> (levelDB: String?, pan: Double?, observedVolume: ChannelStripState.ScalarReadback?, observedPan: ChannelStripState.ScalarReadback?) {
                    func observed(_ control: AXUIElement?, failures: AXPluginInstanceIdentity.FailedReads) -> ChannelStripState.ScalarReadback? {
                        guard let control, !failures.any else { return nil }
                        let readings = AXHelpers.getNonHelpAttributes(control,
                            [kAXValueAttribute, kAXMinValueAttribute, kAXMaxValueAttribute] as [String], runtime: runtime.ax)
                        let numbers = readings.compactMap { reading -> Double? in
                            guard case .success(.some(let value)) = reading,
                                  CFGetTypeID(value) == CFNumberGetTypeID(), let number = value as? NSNumber,
                                  number.doubleValue.isFinite else { return nil }
                            return number.doubleValue
                        }
                        guard numbers.count == 3, numbers[2] > numbers[1],
                              (numbers[1]...numbers[2]).contains(numbers[0]),
                              case .success(.some(let role)) = AXHelpers.getAttributeResult(control,
                                kAXRoleAttribute as String, runtime: runtime.ax) as Result<String?, AXHelpers.AXStatusError>,
                              role == kAXSliderRole as String else { return nil }
                        return .observed(raw: numbers[0], minimum: numbers[1], maximum: numbers[2])
                    }
                    let volumeFailures = AXPluginInstanceIdentity.FailedReads()
                    let volumeAX = AXPluginInstanceIdentity.noting(volumeFailures, over: runtime.ax)
                    let volumeControl = AXLogicProElements.findVolumeFader(in: strip, runtime: volumeAX, requireUnique: window != nil && mixer != nil)
                    let levelDB = volumeControl.flatMap { AXValueExtractors.levelDB(of: $0, runtime: volumeAX) }
                    let panFailures = AXPluginInstanceIdentity.FailedReads()
                    let panAX = AXPluginInstanceIdentity.noting(panFailures, over: runtime.ax)
                    let panControl = AXLogicProElements.findPanControl(in: strip, runtime: panAX, requireUnique: window != nil && mixer != nil)
                    let pan = panControl.flatMap { AXValueExtractors.panValue(of: $0, runtime: panAX) }
                    var observedVolume = observed(volumeControl, failures: volumeFailures)
                    var observedPan = observed(panControl, failures: panFailures)
                    // A missing value is unknown. Only the existing complete owned census
                    // can distinguish an absent control (Master/VCA pan) from a failed read.
                    if window != nil, mixer != nil, !volumeFailures.any, !panFailures.any,
                       volumeControl == nil || panControl == nil,
                       let sliders = AXLogicProElements.completelyReadSliders(in: strip, runtime: runtime.ax) {
                        if sliders.isEmpty, volumeControl == nil, panControl == nil {
                            observedVolume = .noControl; observedPan = .noControl
                        }
                        else if panControl == nil, sliders.count == 1, let volumeControl,
                                CFEqual(sliders[0], volumeControl) { observedPan = .noControl }
                    }
                    // #1571: binaural strips have no pan slider; the census above then calls pan
                    // absent, which is why the mode is read from the strip and not from `pan`.
                    if window != nil, mixer != nil {
                        panMode = AXLogicProElements.panModeObservation(
                            strip: strip, scalarPan: observedPan, runtime: runtime.ax)
                    }
                    return (levelDB, pan, observedVolume, observedPan)
                }
                let scalars: (levelDB: String?, pan: Double?, observedVolume: ChannelStripState.ScalarReadback?, observedPan: ChannelStripState.ScalarReadback?)
                if readingScalarHelp {
                    scalars = readScalars()
                } else {
                    // Scalar Help can move focus. Keep Description-backed values,
                    // without caching intentionally omitted Help as a native failure
                    // for later required send/slot classifiers on the same control.
                    scalars = AXHelpers.HelpReadGuard.$current.withValue(.init(allowHelpReads: false, stop: { false })) {
                        AXHelpers.StripHelpSamples.$current.withValue(nil) { readScalars() }
                    }
                }

                var state = ChannelStripState(
                    trackIndex: index,
                    levelDB: scalars.levelDB,
                    pan: scalars.pan ?? 0
                )
                state.volumeReadback = scalars.observedVolume
                state.panReadback = scalars.observedPan
                state.panModeObservation = panMode
                if let window, let mixer, let document {
                    state.physicalBinding = .init(window: window, mixer: mixer, strip: strip, document: document)
                }
                readStripName(of: strip, into: &state, runtime: runtime)
                if let owner = state.physicalBinding,
                   let observed = AXLogicProElements.typeNumberLabel(in: strip, runtime: runtime.ax) {
                    state.typeLabelObservation = .init(label: observed.label)
                    state.typeLabelBinding = .init(owner: owner, control: observed.control, label: observed.label)
                }
                AXLogicProElements.StripSlots.$readingScalarHelp.withValue(readingScalarHelp) {
                    if readingPlugins { readPluginChain(of: strip, into: &state, runtime: runtime) }
                    // #291: `output` has been on this model since it was written and nothing ever set it, so
                    // `logic://mixer` published a field that was always null. It is read now; `nil` still
                    // means "not identified", never "routed nowhere".
                    if readingRouting {
                        readOutputDestination(of: strip, into: &state, runtime: runtime)
                        readInputSource(of: strip, into: &state, runtime: runtime)
                        // #291: occupancy per send slot, from the send-level knob beside an assigned send's
                        // group. `nil` stays nil — an absent key is "nobody could look", never "no sends".
                        var controls: [AXLogicProElements.AssignedSendMenuControl] = []
                        var runs: [(ordinals: [Int], knobs: [AXUIElement])] = []
                        state.sendEvidence = sendEvidence(of: strip, runtime: runtime.ax,
                            observingAssignedGroup: { controls.append($0) }, observingClusteredKnobs: { runs.append(($0, $1)) })
                        for run in runs {
                            let rows = AXLogicProElements.sendKnobsByRow(ordinals: run.ordinals, knobs: run.knobs,
                                                                         controls: controls, runtime: runtime.ax) ?? [:]
                            for (ordinal, knob) in rows {
                                state.sendRowLevels[ordinal] = AXLogicProElements.occupiedSendSlot(
                                    ordinal: ordinal, knob: knob, runtime: runtime.ax)
                            }
                        }
                        state.assignedSendControls = controls
                        state.sendSlots = state.sendEvidence?.slots
                    }
                }
                return state
            }
            if samples != nil, stop() { return nil }
            channelStrips.append(state)
        }
        return channelStrips
    }

    private static func readStripName(
        of strip: AXUIElement, into state: inout ChannelStripState, runtime: AXLogicProElements.Runtime,
        batching: Bool = false
    ) {
        switch AXPluginInstanceIdentity.stripNameResult(strip, runtime: runtime.ax, batching: batching) {
        case .success(.some(let name)):
            state.name = name
        case .success(nil):
            state.nameReadError = "the strip's Name field was not identified or was ambiguous"
        case .failure(let error):
            state.nameReadError = "the strip's Name field could not be read: \(error.diagnosticLabel)"
        }
    }

    /// One status-preserving read feeds both the legacy value and the optional observation.
    private static func readInputSource(
        of strip: AXUIElement, into state: inout ChannelStripState, runtime: AXLogicProElements.Runtime
    ) {
        let read = AXLogicProElements.inputSlotRead(in: strip, runtime: runtime.ax)
        switch read.reading {
        case .source(let source):
            state.input = source
            state.inputObservation = .init(state: .observedSource, source: source)
            if let owner = state.physicalBinding, let control = read.control {
                state.inputSlotBinding = .init(owner: owner, control: control, source: source)
            }
        case .noSlot:
            state.input = nil
            state.inputObservation = .init(state: .noSlot, source: nil)
        case .unreadable:
            state.input = nil
            state.inputObservation = .init(state: .unreadable, source: nil)
        }
    }

    /// One status-preserving read feeds both the legacy value and the optional observation.
    private static func readOutputDestination(
        of strip: AXUIElement, into state: inout ChannelStripState,
        runtime: AXLogicProElements.Runtime
    ) {
        switch AXLogicProElements.outputSlotReading(in: strip, runtime: runtime.ax) {
        case .destination(let destination):
            state.output = destination
            state.outputObservation = .init(state: .observedDestination, destination: destination)
        case .noSlot:
            state.output = nil
            state.outputObservation = .init(state: .noSlot, destination: nil)
        case .unreadable:
            state.output = nil
            state.outputObservation = .init(state: .unreadable, destination: nil)
        }
    }

    /// `plugins_source: "ax"` says the chain was read and an empty list is an honest empty chain,
    /// so a strip whose children did not read gets no source and says why (#982).
    private static func readPluginChain(
        of strip: AXUIElement, into state: inout ChannelStripState, runtime: AXLogicProElements.Runtime
    ) {
        let failures = AXPluginInstanceIdentity.FailedReads()
        let ax = AXPluginInstanceIdentity.noting(failures, over: runtime.ax)
        let plugins = AXLogicProElements.pluginSlots(in: strip, runtime: ax, observingSlots: { slots in
            state.pluginsFullyObserved = slots.allSatisfy {
                $0.readStatus == .empty || ($0.readStatus == .occupiedReadable && $0.isBypassed != nil)
            }
        })
        if failures.any { state.pluginsFullyObserved = false }
        if let plugins {
            state.plugins = plugins
            state.pluginsSource = "ax"
        } else if AXLogicProElements.childrenIfRead(strip, runtime: runtime.ax) != nil {
            state.pluginsReadError = stripInsertsUnclassifiedMessage
        } else {
            state.pluginsReadError = stripChildrenUnreadMessage
        }
    }

    static func defaultGetChannelStrip(
        params: [String: String],
        runtime: AXLogicProElements.Runtime = .production
    ) -> ChannelResult {
        guard let indexStr = params["index"], let index = Int(indexStr) else {
            return .error("Missing or invalid 'index' parameter")
        }
        let lookup = AXLogicProElements.mixerAreaLookup(runtime: runtime)
        guard let mixer = lookup.mixer else {
            return .error(lookup.childrenUnread ? mixerChildrenUnreadMessage : "Cannot locate mixer — is it visible?")
        }
        guard let enumeration = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: mixer, runtime: runtime.ax) else {
            return .error(mixerChildrenUnreadMessage)
        }
        let strips = enumeration.strips
        guard index >= 0 && index < strips.count else {
            return .error("Channel strip index \(index) out of range")
        }
        let strip = strips[index]
        let levelDB = AXLogicProElements.findVolumeFader(in: strip, runtime: runtime.ax)
            .flatMap { AXValueExtractors.levelDB(of: $0, runtime: runtime.ax) }
        let pan = AXLogicProElements.findPanControl(in: strip, runtime: runtime.ax)
            .flatMap { AXValueExtractors.panValue(of: $0, runtime: runtime.ax) }
            ?? 0.0

        var state = ChannelStripState(trackIndex: index, levelDB: levelDB, pan: pan)
        readStripName(of: strip, into: &state, runtime: runtime)
        readPluginChain(of: strip, into: &state, runtime: runtime)
        readOutputDestination(of: strip, into: &state, runtime: runtime)
        readInputSource(of: strip, into: &state, runtime: runtime)
        state.sendSlots = AXLogicProElements.sendLevelCensus(in: strip, runtime: runtime.ax)?.slots
        return encodeResult(state)
    }

    /// Moves the fader or the pan knob of one channel on its own element: of the strip a `mix_`
    /// reference holds, else of the track header `index`, which is the same channel parameter and
    /// is there without the Mixer.
    static func defaultSetMixerValue(
        params: [String: String],
        target: MixerTarget,
        runtime: AXLogicProElements.Runtime = .production
    ) -> ChannelResult {
        let label = target == .volume ? "volume" : "pan"
        let operation = "mixer.set_\(label)"
        guard let index = params["index"].flatMap(Int.init) else { return .error("Missing 'index' parameter") }
        let requested: SliderRequest
        switch target {
        case .volume:
            guard let level = params["level_db"].flatMap(level) else { return .error("Missing 'level_db' parameter") }
            requested = .level(level)
        case .pan:
            guard let pan = (params["pan"] ?? params["value"]).flatMap(Double.init), (-1...1).contains(pan) else {
                return .error("Missing 'pan' parameter")
            }
            requested = .pan(pan)
        }
        guard !AXHelpers.controlLookupStopped else { return trackLookupInterrupted(operation) }
        let runtime = runtime.stopping(when: { AXHelpers.walkStopped })
        let physical = AXMixerStripBinding.current
        var physicalIndex: Int?
        if let physical, let checked = ControlSelection.checkedSlider, checked.binding.matches(physical) {
            physicalIndex = checked.index
        } else if let physical {
            switch AXHelpers.deadlineSearch({ physical.liveIndex(runtime: runtime) }) {
            case .index(let current): physicalIndex = current
            case .refused(let check, let observed):
                guard !AXHelpers.controlLookupStopped else { return trackLookupInterrupted(operation) }
                return .error(HonestContract.encodeStateC(error: .staleTargetReference,
                    hint: "Logic's Mixer no longer shows the strip this reference was read from; nothing was moved. "
                        + "Changing the Mixer's view or its strips makes new ones. Call refresh_cache, read "
                        + "logic://mixer again and use the new mixer_strip_ref.",
                    extras: observed.merging(["operation": operation, "write_attempted": false, "failed_check": check]) { $1 }))
            }
        }
        let position = physicalIndex ?? index
        let targetIdentity: [String: Any] = [
            (physical == nil ? "track_index" : "mixer_strip_index"): position,
            "control": label,
        ]

        var headerReadForDiagnostics: AXLogicProElements.TrackHeaderRead = .unavailable
        let slider: AXUIElement?
        var header: AXUIElement?
        if let physical {
            slider = AXHelpers.deadlineSearch {
                switch target {
                case .volume: AXLogicProElements.findVolumeFader(in: physical.strip, runtime: runtime.ax, requireUnique: true)
                case .pan: AXLogicProElements.findPanControl(in: physical.strip, runtime: runtime.ax, requireUnique: true)
                }
            }
        } else {
            func control(in header: AXUIElement) -> AXUIElement? {
                switch target {
                case .volume:
                    return AXLogicProElements.findVolumeFader(in: header, runtime: runtime.ax)
                case .pan:
                    return AXLogicProElements.findPanControlInHeader(header, runtime: runtime.ax)
                }
            }

            var resolved: AXUIElement?
            if let arrangeWindow = AXHelpers.deadlineSearch({ AXLogicProElements.mainWindow(runtime: runtime) }) {
                headerReadForDiagnostics = AXHelpers.deadlineSearch {
                    AXTrackHeaderRailCache.shared.headers(in: arrangeWindow, runtime: runtime)
                }
                if case .read(let headers) = headerReadForDiagnostics,
                   index >= 0, index < headers.count {
                    header = headers[index]
                    resolved = AXHelpers.deadlineSearch { control(in: headers[index]) }
                    let mayRaise = runtime.observeFrontmost == nil || runtime.logicProPID().map {
                        runtime.focusedApplicationPID() == $0
                    } == true
                    if resolved == nil, mayRaise, !AXHelpers.controlLookupStopped,
                       AXHelpers.performAction(
                        arrangeWindow, kAXRaiseAction as String, runtime: runtime.ax
                       ) {
                        // Logic 13 can keep a complete background header population while omitting
                        // its pan/volume descendants until the Arrange window is foreground. Raise
                        // only the exact window already resolved above, settle once, then bind the
                        // control from one fresh read of that same window. No global key command or
                        // arbitrary front-window action is used.
                        usleep(100_000)
                        headerReadForDiagnostics = AXLogicProElements.allTrackHeadersRead(
                            in: arrangeWindow, runtime: runtime
                        )
                        if case .read(let refreshedHeaders) = headerReadForDiagnostics,
                           index < refreshedHeaders.count {
                            header = refreshedHeaders[index]
                            resolved = AXHelpers.deadlineSearch { control(in: refreshedHeaders[index]) }
                        }
                    }
                }
            }
            slider = resolved
        }
        guard !AXHelpers.controlLookupStopped else { return trackLookupInterrupted(operation) }
        guard let slider else {
            if physical != nil {
                return .error(HonestContract.encodeStateC(error: .elementNotFound,
                    hint: "The referenced physical Mixer strip exposes no \(label) control.",
                    extras: ["operation": operation, "write_attempted": false]))
            }
            // #543: this refusal used to say only "cannot locate", which cannot be acted on by the
            // person who hit it and cannot be diagnosed by anyone who cannot reproduce it. Three steps
            // can fail here and they need different fixes: the track-header LIST was not found at all,
            // the header at this INDEX was not found (a count mismatch — the enumerator keeps only
            // `AXLayoutItem` children when any exist, so a header of another role shifts every index
            // after it), or the header was found and contains no `AXSlider` within the search depth.
            // Report which, with the counts that distinguish them. Structural facts only — roles,
            // counts, an index — no track name or other user content.
            // Read the rail ONCE, status-preserving. `allTrackHeaders` flattens three
            // different answers into one empty array, and this receipt's entire job is to
            // name which of them happened — reporting "list not found, header_count 0" for
            // a rail that WAS found but could not be traversed sends the reader hunting for
            // a missing Tracks area that is on screen. Zero is evidence only in `.read([])`.
            let headersRead = headerReadForDiagnostics

            // nil = the header at `index` WAS resolved; the slider search decides the step.
            var stepBeforeHeader: String?
            var headerCount: Int?
            var headerAtIndex: AXUIElement?
            switch headersRead {
            case .unavailable:
                stepBeforeHeader = "track_header_list_not_found"
            case .unreadable:
                // The rail exists; AX refused to enumerate it. Not an empty project.
                stepBeforeHeader = "track_header_list_unreadable"
            case .read(let headers):
                headerCount = headers.count
                // Index into the array we just read. Re-resolving via `findTrackHeader`
                // walks the tree a second time, so a track added or removed between the
                // two reads produced a receipt that contradicted itself — a header_count
                // of 3 next to "no_header_at_index" for index 1 — and named a wrong root
                // cause with full confidence.
                if headers.isEmpty {
                    stepBeforeHeader = "track_header_list_empty"
                } else if index >= 0 && index < headers.count {
                    headerAtIndex = headers[index]
                } else {
                    stepBeforeHeader = "no_header_at_index"
                }
            }
            let sliderCount = headerAtIndex.map { header in
                AXHelpers.deadlineSearch { AXHelpers.findAllDescendants(of: header, role: kAXSliderRole, maxDepth: 4, runtime: runtime.ax).count }
            }
            guard !AXHelpers.controlLookupStopped else { return trackLookupInterrupted(operation) }
            let resolvedStep = stepBeforeHeader ?? ((sliderCount ?? 0) == 0
                ? "header_has_no_slider_within_depth_4"
                : "sliders_present_but_none_selected")
            var lookup: [String: Any] = [
                "failed_step": resolvedStep,
                "requested_index": index,
            ]
            // Only a successful read may state a count. Publishing 0 for an unreadable or
            // absent rail asserts "this project has no tracks", which we did not observe.
            if let headerCount { lookup["header_count"] = headerCount }
            if let sliderCount { lookup["sliders_in_header"] = sliderCount }
            return .error(HonestContract.encodeStateC(
                error: .elementNotFound,
                hint: "Cannot locate \(label) control for track \(index) — \(resolvedStep)",
                extras: [
                    "operation": operation,
                    "track": index,
                    "requested": requested.json,
                    "target_identity": targetIdentity,
                    "control_lookup": lookup,
                    "write_attempted": false,
                    "recovery_hint": "Ensure track \(index) exists and the Tracks area is shown.",
                ]
            ))
        }

        if ControlSelection.headerOnly && !ControlSelection.headerWriteAllowed(index, runtime: runtime) {
            return .error(HonestContract.encodeStateC(error: .selectionNotExclusive,
                hint: "The header selection could not be verified.", extras: ["track": index, "write_attempted": false]))
        }
        // A header element is a row, not a track (LB-81): while the slider moves, the row has to keep
        // showing the name it showed at the start.
        func name() -> String? {
            header.flatMap { try? AXValueExtractors.extractTrackNameResult(from: $0, runtime: runtime.ax).get() }
        }
        let nameBefore = name()
        guard !AXHelpers.controlLookupStopped else { return trackLookupInterrupted(operation) }
        func isCurrent() -> Bool {
            guard let physical else { return name() == nameBefore && !AXHelpers.controlLookupStopped }
            // The strip can stay while Logic puts a new control in it.
            let now = target == .volume
                ? AXLogicProElements.findVolumeFader(in: physical.strip, runtime: runtime.ax, requireUnique: true)
                : AXLogicProElements.findPanControl(in: physical.strip, runtime: runtime.ax, requireUnique: true)
            return physical.currentIndex(runtime: runtime) != nil && now.map { CFEqual($0, slider) } == true && !AXHelpers.controlLookupStopped
        }
        return moveSlider(slider, to: requested, runtime: runtime.ax, isCurrent: isCurrent, extras: [
            "operation": operation,
            (physical == nil ? "track" : "mixer_strip_index"): position,
            "control": label,
            "target_identity": targetIdentity,
        ])
    }

    enum SliderRequest {
        /// In dB, `-.infinity` for silence.
        case level(Double)
        /// -1 (left) to 1 (right).
        case pan(Double)

        var json: Any {
            switch self {
            case .level(let level): levelText(level)
            case .pan(let pan): pan
            }
        }
    }

    /// One fader or pan knob to the requested value, and what it shows afterwards. State A only when it
    /// stands exactly there; a level it has no step for is refused before anything moves.
    static func moveSlider(
        _ slider: AXUIElement, to request: SliderRequest, runtime: AXHelpers.Runtime, isCurrent: () -> Bool,
        extras identity: [String: Any]
    ) -> ChannelResult {
        var extras = identity.merging([
            "requested": request.json, "verify_source": "ax_slider", "write_method": "ax_increment_decrement",
            "write_attempted": false,
        ]) { _, new in new }
        func refused(_ error: HonestContract.FailureError, _ hint: String) -> ChannelResult {
            if AXHelpers.controlLookupStopped, extras["write_attempted"] as? Bool == false,
               let operation = identity["operation"] as? String { return trackLookupInterrupted(operation) }
            return .error(HonestContract.encodeStateC(error: error, hint: hint, extras: extras))
        }
        guard let range = AXValueExtractors.extractSliderRange(slider, runtime: runtime), range.max > range.min,
              let raw = AXValueExtractors.extractSliderValue(slider, runtime: runtime), raw.isFinite else {
            return refused(.readbackUnavailable, "The control's value and range did not read; nothing was moved.")
        }
        func text() -> String? { AXValueExtractors.extractValueDescription(slider, runtime: runtime) }
        let distance: (SliderReading) -> Double?
        let verifyLevel: Bool
        switch request {
        case .level(let target):
            verifyLevel = true
            if let refusal = levelBetweenSteps(target, on: .fader, extras: extras) { return refusal }
            guard let before = text().flatMap(level) else {
                return refused(.readbackUnavailable, "Logic shows no level on this fader; nothing was moved.")
            }
            extras["level_db_before"] = levelText(before)
            distance = { levelDistance(from: $0.text, to: target) }
        case .pan(let target):
            verifyLevel = false
            // The nearest of Logic's 128 steps; its centre is a step of its own.
            let centre = AXValueExtractors.panCentre(of: range)
            let goal = (centre + (target < 0 ? target * (centre - range.min) : target * (range.max - centre))).rounded()
            extras["target_raw"] = goal
            extras["observed_before"] = AXValueExtractors.panValue(raw: raw, range: range)
            distance = { goal - $0.raw }
        }
        let result = stepSlider(slider, runtime: runtime, isCurrent: isCurrent, verifyLevel: verifyLevel,
                                willMove: { extras["write_attempted"] = true }, distance: distance)
        let moved = extras["write_attempted"] as? Bool == true
        // Read once more, from the control that was asked for.
        let current = isCurrent()
        let landed = current ? AXValueExtractors.extractSliderValue(slider, runtime: runtime) : nil
        extras["observed_raw"] = landed ?? NSNull()
        var finalText: String?
        switch request {
        case .level:
            finalText = current ? text() : nil
            extras["level_db"] = finalText.flatMap(level).map(levelText) ?? NSNull()
            extras["neighbouring_levels"] = result.neighbours
        case .pan:
            extras["observed"] = landed.map { AXValueExtractors.panValue(raw: $0, range: range) } ?? NSNull()
        }
        guard current, let landed else {
            if !moved { return refused(.staleTargetReference, "The control changed before the first move; nothing was moved.") }
            return .success(HonestContract.encodeStateB(reason: .readbackUnavailable, extras: extras))
        }
        if case .reached(let reading) = result, reading.raw == landed,
           distance(.init(raw: landed, text: finalText)) == 0 {
            extras["changed"] = landed != raw
            return .success(HonestContract.encodeStateA(extras: extras))
        }
        if !moved { return refused(.readbackUnavailable, "The control's value did not read; nothing was moved.") }
        return .success(HonestContract.encodeStateB(reason: .readbackMismatch, extras: extras))
    }

    /// The Master strip's own fader. It has to be on show: with none, or two, nothing is moved.
    static func defaultSetMasterLevel(params: [String: String], runtime: AXLogicProElements.Runtime = .production) -> ChannelResult {
        let operation = "mixer.set_master_volume"
        guard let level = params["level_db"].flatMap(level) else { return .error("Missing 'level_db' parameter") }
        var extras: [String: Any] = ["operation": operation, "requested": levelText(level)]
        func refused(_ hint: String) -> ChannelResult {
            .error(HonestContract.encodeStateC(error: .readbackUnavailable, hint: "\(operation) moved nothing: \(hint)",
                extras: extras.merging(["write_attempted": false]) { _, new in new }))
        }
        guard let mixer = AXLogicProElements.getMixerArea(runtime: runtime),
              let strips = AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: mixer, runtime: runtime.ax)?.strips else {
            return refused("the Mixer strips could not be read. Show the Mixer.")
        }
        let masters = strips.filter { AXLogicProElements.isMasterStrip($0, runtime: runtime.ax) }
        guard masters.count == 1, let master = masters.first,
              let fader = AXLogicProElements.findVolumeFader(in: master, runtime: runtime.ax, requireUnique: true) else {
            return refused("\(masters.count) Master strips are shown in the Mixer. Show Logic's Master strip: "
                + "the Mixer's Master/VCA filter has to be on.")
        }
        extras["strip"] = AXPluginInstanceIdentity.stripName(master, runtime: runtime.ax) ?? NSNull()
        extras["control"] = "volume"
        return moveSlider(fader, to: .level(level), runtime: runtime.ax,
                          isCurrent: { AXLogicProElements.isMasterStrip(master, runtime: runtime.ax) }, extras: extras)
    }
}
