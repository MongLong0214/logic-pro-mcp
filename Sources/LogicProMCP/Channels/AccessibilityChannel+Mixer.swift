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
        return encodeResult(states)
    }

    /// Typed poll transport retains the same native extraction's physical observations.
    static func defaultGetMixerStates(
        runtime: AXLogicProElements.Runtime, stoppingWhen stop: () -> Bool
    ) -> (states: [ChannelStripState]?, yielded: Bool) {
        enum PollYield: Error { case requested }
        if stop() { return (nil, true) }
        guard case .found(let window) = AXLogicProElements.arrangeWindowRead(runtime: runtime)
        else { return (nil, false) }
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
        return (states, stop())
    }

    /// The full and request-owned readers share extraction from an already-bound population.
    static func readChannelStrips(
        from strips: [AXUIElement], runtime: AXLogicProElements.Runtime,
        window: AXUIElement? = nil, mixer: AXUIElement? = nil,
        readingPlugins: Bool = true, readingRouting: Bool = true,
        readingScalarHelp: Bool = true, sharingHelpWithinBoundStripRead: Bool = false,
        stoppingWhen stop: () -> Bool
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
            let ownsAcquisition = (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil
            // A poller's strip came from this exact window/Mixer population, and is read-only.
            // Freeze only its raw Help statuses for this one strip extraction so independent
            // classifiers do not repeat the same focus-moving native read. The next strip and
            // next poll get new samples; callers without the bound-poll signal retain the owned
            // acquisition requirement.
            let readOnlyBound = sharingHelpWithinBoundStripRead && window != nil && mixer != nil
            let samples = ownsAcquisition || readOnlyBound
                ? AXHelpers.StripHelpSamples(permitsReadOnlyBoundExtraction: readOnlyBound) : nil
            let state = AXHelpers.StripHelpSamples.$current.withValue(samples) {
                var panMode: PanModeObservation? = nil
                func readScalars() -> (volume: Double?, pan: Double?, observedVolume: ChannelStripState.ScalarReadback?, observedPan: ChannelStripState.ScalarReadback?) {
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
                    let volume = volumeControl.flatMap { AXValueExtractors.extractLogicMixerFaderValue($0, runtime: volumeAX) }
                    let panFailures = AXPluginInstanceIdentity.FailedReads()
                    let panAX = AXPluginInstanceIdentity.noting(panFailures, over: runtime.ax)
                    let panControl = AXLogicProElements.findPanControl(in: strip, runtime: panAX, requireUnique: window != nil && mixer != nil)
                    let pan = panControl.flatMap { AXValueExtractors.extractCenteredSliderValue($0, runtime: panAX) }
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
                    return (volume, pan, observedVolume, observedPan)
                }
                let scalars: (volume: Double?, pan: Double?, observedVolume: ChannelStripState.ScalarReadback?, observedPan: ChannelStripState.ScalarReadback?)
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
                    volume: scalars.volume ?? 0,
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
                if readingPlugins { readPluginChain(of: strip, into: &state, runtime: runtime) }
                // #291: `output` has been on this model since it was written and nothing ever set it, so
                // `logic://mixer` published a field that was always null. It is read now; `nil` still
                // means "not identified", never "routed nowhere".
                if readingRouting {
                    readOutputDestination(of: strip, into: &state, runtime: runtime)
                    readInputSource(of: strip, into: &state, runtime: runtime)
                    // #291: occupancy per send slot, from the send-level knob beside an assigned send's
                    // group. `nil` stays nil — an absent key is "nobody could look", never "no sends".
                    state.sendSlots = AXLogicProElements.sendSlotObservations(in: strip, runtime: runtime.ax)
                }
                return state
            }
            if samples != nil, stop() { return nil }
            channelStrips.append(state)
        }
        return channelStrips
    }

    private static func readStripName(
        of strip: AXUIElement, into state: inout ChannelStripState, runtime: AXLogicProElements.Runtime
    ) {
        switch AXPluginInstanceIdentity.stripNameResult(strip, runtime: runtime.ax) {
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
        let volume = AXLogicProElements.findVolumeFader(in: strip, runtime: runtime.ax)
            .flatMap { AXValueExtractors.extractLogicMixerFaderValue($0, runtime: runtime.ax) }
            ?? 0.0
        let pan = AXLogicProElements.findPanControl(in: strip, runtime: runtime.ax)
            .flatMap { AXValueExtractors.extractCenteredSliderValue($0, runtime: runtime.ax) }
            ?? 0.0

        var state = ChannelStripState(trackIndex: index, volume: volume, pan: pan)
        readStripName(of: strip, into: &state, runtime: runtime)
        readPluginChain(of: strip, into: &state, runtime: runtime)
        readOutputDestination(of: strip, into: &state, runtime: runtime)
        readInputSource(of: strip, into: &state, runtime: runtime)
        state.sendSlots = AXLogicProElements.sendSlotObservations(in: strip, runtime: runtime.ax)
        return encodeResult(state)
    }

    static func defaultSetMixerValue(
        params: [String: String],
        target: MixerTarget,
        runtime: AXLogicProElements.Runtime = .production,
        // The batched read the final samples use (value, minimum and maximum in one message).
        // Production leaves it nil and uses the runtime's own `AXUIElementCopyMultipleAttributeValues`;
        // it is a seam so a test can script that one message without changing how every other
        // lookup in the runtime reads.
        sliderBatch: (@Sendable (AXUIElement, [String]) -> Result<[AnyObject], AXHelpers.AXStatusError>)? = nil,
        // The waits and the clock of the final verification (retry backoff, the settle loop and its
        // 25 ms bound). Seams so a test can drive them with a virtual clock and no wall time.
        sleep sleepOverride: ((UInt32) -> Void)? = nil,
        uptime: () -> Double = { ProcessInfo.processInfo.systemUptime }
    ) -> ChannelResult {
        // Accept both `value` (legacy) and `volume`/`pan` (dispatcher-side aliases)
        // — same contract-drift class of bug as transport.set_tempo's bpm/tempo.
        guard let indexStr = params["index"], let index = Int(indexStr) else {
            return .error("Missing 'index' parameter")
        }
        let label = target == .volume ? "volume" : "pan"
        guard let valueStr = params["value"] ?? params[label],
              let value = Double(valueStr) else {
            return .error("Missing 'value' or '\(label)' parameter")
        }
        let operation = target == .volume ? "mixer.set_volume" : "mixer.set_pan"
        let physical = AXMixerStripBinding.current
        let headerVolume = physical == nil && target == .volume
        func sampleWait(_ delay: UInt32) {
            if headerVolume && delay == 2_000 {
                MixerSettle.waitForFaderSample(delay)
            } else {
                usleep(delay)
            }
        }
        let sleepMicros = sleepOverride ?? sampleWait
        let physicalIndex = physical?.currentIndex(runtime: runtime)
        if physical != nil, physicalIndex == nil {
            return .error(HonestContract.encodeStateC(error: .staleTargetReference,
                hint: "The referenced physical Mixer strip is no longer in its observed project/window.",
                extras: ["operation": operation, "write_attempted": false]))
        }
        let position = physicalIndex ?? index
        let positionKey = physical == nil ? "track" : "mixer_strip_index"
        let targetIdentity: [String: Any] = [
            (physical == nil ? "track_index" : "mixer_strip_index"): position,
            "control": label,
        ]

        // #107: target the per-track fader/pan slider in the track HEADER. It is
        // the same channel parameter as the mixer-strip control but identity-safe
        // (it belongs to exactly track `index`, so we can never write the wrong
        // strip the way positional indexing into a 2-strip Inspector mixer could)
        // and is available without the Mixer being visible. AXIncrement/AXDecrement
        // move these sliders in deterministic ~10-raw-unit detents; we converge to
        // the nearest detent and read back every step. #973: an AXValue write does
        // not jump to the written value (`set 0.5` on a 0.76 fader looked unmoved),
        // but on Logic 12.3.1 it moved one raw unit toward it, which the fine phase uses.
        var headerReadForDiagnostics: AXLogicProElements.TrackHeaderRead = .unavailable
        let slider: AXUIElement?
        if let physical {
            switch target {
            case .volume: slider = AXLogicProElements.findVolumeFader(in: physical.strip, runtime: runtime.ax, requireUnique: true)
            case .pan: slider = AXLogicProElements.findPanControl(in: physical.strip, runtime: runtime.ax, requireUnique: true)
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
            if let arrangeWindow = AXLogicProElements.mainWindow(runtime: runtime) {
                headerReadForDiagnostics = AXTrackHeaderRailCache.shared.headers(
                    in: arrangeWindow, runtime: runtime
                )
                if case .read(let headers) = headerReadForDiagnostics,
                   index >= 0, index < headers.count {
                    resolved = control(in: headers[index])
                    if resolved == nil,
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
                            resolved = control(in: refreshedHeaders[index])
                        }
                    }
                }
            }
            slider = resolved
        }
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
            let sliderCount = headerAtIndex.map {
                AXHelpers.findAllDescendants(of: $0, role: kAXSliderRole, maxDepth: 4, runtime: runtime.ax).count
            }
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
                    "requested": value,
                    "target_identity": targetIdentity,
                    "control_lookup": lookup,
                    "recovery_hint": "Ensure track \(index) exists and the Tracks area is shown.",
                ]
            ))
        }

        func controlIsCurrent() -> Bool {
            guard let physical else { return true }
            guard physical.currentIndex(runtime: runtime) != nil else { return false }
            let current: AXUIElement?
            switch target {
            case .volume: current = AXLogicProElements.findVolumeFader(in: physical.strip, runtime: runtime.ax, requireUnique: true)
            case .pan: current = AXLogicProElements.findPanControl(in: physical.strip, runtime: runtime.ax, requireUnique: true)
            }
            return current.map { CFEqual($0, slider) } == true
        }

        // #973: retried like `readSlider` below (#685). This read decides State A versus State B
        // too, and one dropped read here reported an exact landing as `readback_unavailable`.
        func readContract(range: AXValueExtractors.SliderRange) -> Double? {
            guard controlIsCurrent() else { return nil }
            var wait: UInt32 = 25_000
            for _ in 0..<4 {
                let value: Double?
                switch target {
                case .volume: value = AXValueExtractors.extractLogicMixerFaderValue(slider, runtime: runtime.ax)
                case .pan: value = physical == nil
                    ? AXValueExtractors.headerPanContract(slider, range: range, runtime: runtime.ax)
                    : AXValueExtractors.extractCenteredSliderValue(slider, runtime: runtime.ax)
                }
                if let value { return value }
                usleep(wait)
                wait *= 2
            }
            return nil
        }

        /// The public value of ONE raw reading under the range read in the same sample, by the same
        /// conversion `readContract` applies to a fresh read. The final verdict takes its raw and
        /// public value from the same reading, never from two reads that may have seen different
        /// slider positions, and never against a scale other than the one the slider has now.
        func usable(_ range: AXValueExtractors.SliderRange?) -> Bool {
            guard let range else { return false }
            return range.min.isFinite && range.max.isFinite && (range.max - range.min).isFinite && range.max > range.min
        }
        func contract(forRaw raw: Double, range: AXValueExtractors.SliderRange) -> Double? {
            guard usable(range), raw.isFinite else { return nil }
            let converted: Double?
            switch target {
            case .volume:
                converted = AXValueExtractors.logicMixerFaderValue(raw: raw, range: range)
            case .pan:
                if physical == nil {
                    converted = AXValueExtractors.headerPanContract(raw: raw, range: range)
                } else {
                    converted = range.min < 0 && range.max > 0
                        ? AXValueExtractors.centeredSliderValue(raw: raw, range: range)
                        : AXValueExtractors.normalizedSliderValue(raw: raw, range: range)
                }
            }
            // A conversion that did not come out finite is no public value and is never serialized.
            return converted.flatMap { $0.isFinite ? $0 : nil }
        }

        /// One coherent observation of the slider: its value and its range from ONE Accessibility
        /// message (`AXUIElementCopyMultipleAttributeValues`), so the raw value and the scale it is
        /// read on describe one slider state. Reads of value, minimum and maximum in separate
        /// calls can straddle a change of the range. `nil` is no usable observation: the batch
        /// failed, returned fewer than three values, or carried an AX error or a non-number for
        /// one of them. A non-finite bound is reported as a missing range, never as a number.
        /// Only a runtime that has no batch seam at all (a test double; the production runtime
        /// always has it) falls back to separate reads.
        struct SliderObservation {
            let raw: Double
            let range: AXValueExtractors.SliderRange?
        }
        /// One attempt. `gone`: the control is no longer the one that was written (stop at once, a
        /// retry cannot bring it back). `partial`: a valid value with a bound that did not read
        /// (retried, like a dropped value read). `failed`: nothing usable (retried).
        enum SliderRead {
            case sample(SliderObservation)
            case partial(SliderObservation)
            case failed
            case gone
        }
        func observeSliderOnce() -> SliderRead {
            guard controlIsCurrent() else { return .gone }
            let names = [kAXValueAttribute as String, kAXMinValueAttribute as String, kAXMaxValueAttribute as String]
            guard let batch = sliderBatch ?? runtime.ax.attributeValuesResult else {
                guard let raw = AXValueExtractors.extractSliderValue(slider, runtime: runtime.ax), raw.isFinite
                else { return .failed }
                guard let live = AXValueExtractors.extractSliderRange(slider, runtime: runtime.ax) else {
                    return .partial(SliderObservation(raw: raw, range: nil))
                }
                guard live.min.isFinite, live.max.isFinite else {
                    return .sample(SliderObservation(raw: raw, range: nil))
                }
                return .sample(SliderObservation(raw: raw, range: live))
            }
            guard case .success(let values) = batch(slider, names), values.count == names.count else { return .failed }
            func number(_ value: AnyObject) -> Double? {
                if CFGetTypeID(value) == CFNullGetTypeID() { return nil }
                if CFGetTypeID(value) == AXValueGetTypeID() { return nil }
                return (value as? NSNumber)?.doubleValue
            }
            let rawValue: Double?
            if let text = values[0] as? String { rawValue = Double(text) } else { rawValue = number(values[0]) }
            guard let raw = rawValue, raw.isFinite else { return .failed }
            // A bound that did not read (error, null, not a number) may come back on a retry.
            guard let low = number(values[1]), let high = number(values[2]) else {
                return .partial(SliderObservation(raw: raw, range: nil))
            }
            // A bound that read as a non-finite number is an answer, not a dropout.
            guard low.isFinite, high.isFinite else { return .sample(SliderObservation(raw: raw, range: nil)) }
            return .sample(SliderObservation(raw: raw, range: AXValueExtractors.SliderRange(min: low, max: high)))
        }
        /// Retried with the same backoff as the plain value reads: a dropped read, or a value with a
        /// bound that did not read, is the absence of an answer. A control that is gone stops it.
        func observeSlider() -> SliderObservation? {
            var wait: UInt32 = 25_000
            var lastPartial: SliderObservation?
            for _ in 0..<4 {
                switch observeSliderOnce() {
                case .sample(let observation): return observation
                case .gone: return nil
                case .partial(let observation): lastPartial = observation
                case .failed: break
                }
                sleepMicros(wait)
                wait *= 2
            }
            return lastPartial
        }
        func sameScale(_ a: AXValueExtractors.SliderRange?, _ b: AXValueExtractors.SliderRange?) -> Bool {
            guard let a, let b else { return false }
            return a.min == b.min && a.max == b.max
        }

        // Derive the header fader's target, first direction and before value from
        // one sample. Separate AX reads can straddle a scale change and send the
        // first nudge away from the target. Never fill a partial batch with them.
        let batchOpening = headerVolume && runtime.ax.attributeValuesResult != nil
        let opening = batchOpening ? observeSlider() : nil
        let startingRange = batchOpening ? opening?.range
            : AXValueExtractors.extractSliderRange(slider, runtime: runtime.ax)
        guard let range = startingRange, usable(range),
              opening.map({ (range.min...range.max).contains($0.raw) }) ?? true else {
            var details: [String: Any] = [
                "operation": operation, positionKey: position, "requested": value,
                "target_identity": targetIdentity, "verify_source": "ax_slider",
            ]
            if batchOpening { details["write_attempted"] = false }
            return .error(HonestContract.encodeStateC(
                error: .readbackUnavailable,
                hint: batchOpening ? "Cannot read a consistent volume and range for track \(position)"
                    : "\(label) slider for \(physical == nil ? "track" : "Mixer strip") \(position) exposes no AX range",
                extras: details
            ))
        }
        let observedBefore = opening.map { AXValueExtractors.logicMixerFaderValue(raw: $0.raw, range: range) }
            ?? readContract(range: range)

        // Desired raw AX value for the requested contract value.
        let targetRaw: Double
        switch target {
        case .volume:
            targetRaw = AXValueExtractors.logicMixerFaderContractToRaw(value, range: range)
        case .pan:
            if physical != nil, range.min < 0, range.max > 0 {
                targetRaw = value < 0 ? value * abs(range.min) : value * range.max
            } else {
                let center = (range.min + range.max) / 2.0
                let half = (range.max - range.min) / 2.0
                targetRaw = center + min(max(value, -1.0), 1.0) * half
            }
        }

        // Closed-loop AXIncrement/AXDecrement nudge toward `targetRaw`. Stops on
        // reaching/crossing the target (landing on the nearer detent) or when no
        // detent moves the value (rail / unresponsive).
        // #685: both exits below used to be silent, and the measurement showed what that cost. On
        // the FIRST call of a fresh process — where the AX round trip is slow and the read
        // intermittently fails — the loop abandoned the write partway, four runs of four, moving
        // 58% to 87% of the requested travel and returning success with the fader left somewhere
        // nobody asked for.
        //
        // A nil read is the ABSENCE of an answer, not the answer "it did not move", so it is
        // retried with backoff before being treated as terminal. And a value unchanged 25ms after
        // an increment is a rail OR a read that has not caught up; those are indistinguishable at
        // that timescale, so stagnation is confirmed against a longer settle before it is believed.
        func readSlider() -> Double? {
            guard controlIsCurrent() else { return nil }
            var wait: UInt32 = 25_000
            for _ in 0..<4 {
                if let value = AXValueExtractors.extractSliderValue(slider, runtime: runtime.ax) {
                    return value
                }
                usleep(wait)
                wait *= 2
            }
            return nil
        }

        // MixerSettle can return its last sample after a failed confirmation.
        // Require the final two observations to agree on the original
        // scale. If still at the old position, wait the whole settle interval.
        func confirmedPosition(after start: Double) -> Double? {
            var previous: Double?
            var repeated = false
            var changed = false
            let position = MixerSettle.read(after: start, sleep: sampleWait) {
                guard case .sample(let sample) = observeSliderOnce(), sameScale(sample.range, range),
                      (range.min...range.max).contains(sample.raw) else {
                    repeated = false
                    return nil
                }
                changed = changed || sample.raw != start
                repeated = sample.raw == previous
                previous = sample.raw
                return sample.raw
            }
            // Returning to the old reading after seeing movement cannot
            // establish that the fader stayed there throughout the check.
            guard repeated, position != start || !changed else { return nil }
            return position
        }

        let detentRawStep = 10
        // #973: each AXValue write moves the header slider one raw unit toward
        // the requested value. Keep one budget for all such writes, including
        // any needed to resolve a disputed coarse movement.
        let rawUnitRange = range.max - range.min > 2
        var fineSteps = 0
        var lastFineWriteFrom: Double?
        var fineWriteReadMovingAway = false
        let maxFineSteps = detentRawStep
        func moveTowardTarget(from cur: Double, previousDetent: Double? = nil) -> Double? {
            guard rawUnitRange, fineSteps < maxFineSteps else { return nil }
            guard controlIsCurrent() else { return nil }
            guard AXHelpers.setAttribute(
                slider, kAXValueAttribute as String, NSNumber(value: targetRaw), runtime: runtime.ax
            ) else { return nil }
            fineSteps += 1
            lastFineWriteFrom = cur
            // Until the first absolute write settles, both pre-write positions
            // count as unchanged. A replay of either must keep polling.
            func readProgress() -> Double? {
                MixerSettle.read(after: cur, sleep: sampleWait) {
                    guard let value = readSlider() else { return nil }
                    return value == previousDetent ? cur : value
                }
            }
            var next = readProgress()
            if next == cur || (next == nil && previousDetent != nil) {
                // A missing read already spent the readSlider backoff. After
                // either delay, settle the disputed step without reissuing it.
                if next == cur { usleep(150_000) }
                next = previousDetent == nil ? readSlider() : readProgress()
            }
            guard var position = next else { return nil }
            if let previousDetent, abs(position - targetRaw) >= abs(cur - targetRaw) {
                // No progress from the apparent landing. The nudge may have
                // been ignored. Resume only from a confirmed original position
                // or one fine step toward the target from there.
                guard let live = confirmedPosition(after: previousDetent) else { return nil }
                if live == previousDetent || live == previousDetent + (previousDetent < targetRaw ? 1 : -1) {
                    lastFineWriteFrom = previousDetent
                    return live
                }
                position = live
            }
            guard abs(position - targetRaw) < abs(cur - targetRaw) else {
                fineWriteReadMovingAway = abs(position - targetRaw) > abs(cur - targetRaw)
                return nil
            }
            return position
        }

        func settleNudge(after start: Double) -> Double? {
            var result = MixerSettle.read(after: start, sleep: sampleWait, read: readSlider)
            if result == start {
                usleep(150_000)
                result = readSlider() ?? (headerVolume ? nil : start)
            }
            guard headerVolume else { return result }
            // An intermediate reading can look closer, yet acting from it
            // can skip the nearer detent. Only a full or rail-clipped step
            // toward the target can proceed without a fresh confirmation.
            let delta = start < targetRaw ? Double(detentRawStep) : -Double(detentRawStep)
            let expected = min(range.max, max(range.min, start + delta))
            if let result, result != start, result == expected,
               abs(result - targetRaw) <= abs(start - targetRaw) {
                return result
            }
            // Keep polling while the same partial step is on display.
            let pending = result == expected ? start : (result ?? start)
            guard let live = confirmedPosition(after: pending) else { return nil }
            if live == start { return result == start ? start : nil }
            let advanced = start < targetRaw ? live > start : live < start
            return advanced ? live : nil
        }

        var finishWithFineSteps = rawUnitRange
        let startRaw = opening?.raw ?? readSlider()
        var current = startRaw
        var steps = 0
        var stagnant = 0
        let maxSteps = 64
        while let cur = current, steps < maxSteps {
            if abs(cur - targetRaw) < 0.5 { break }
            let goingUp = cur < targetRaw
            // A clipped first nudge cannot be undone with the opposite
            // action. If the opening position is closer than the rail,
            // approach the target from there with the bounded fine phase.
            let rail = goingUp ? range.max : range.min
            if headerVolume, rawUnitRange, steps == 0, abs(rail - cur) < Double(detentRawStep),
               abs(cur - targetRaw) < abs(rail - targetRaw) { break }
            guard controlIsCurrent() else { break }
            _ = AXHelpers.performAction(slider, goingUp ? kAXIncrementAction : kAXDecrementAction, runtime: runtime.ax)
            steps += 1
            guard var next = settleNudge(after: cur) else {
                if headerVolume { finishWithFineSteps = false }
                break
            }
            let crossed = (cur < targetRaw && next >= targetRaw) || (cur > targetRaw && next <= targetRaw)
            if crossed {
                // Land on whichever of cur/next is closer to the target.
                if abs(cur - targetRaw) < abs(next - targetRaw) {
                    guard controlIsCurrent() else { break }
                    _ = AXHelpers.performAction(slider, goingUp ? kAXDecrementAction : kAXIncrementAction, runtime: runtime.ax)
                    _ = MixerSettle.read(after: next, sleep: sampleWait, read: readSlider)
                }
                break
            }
            // A measured header detent can already be closer than the next
            // one. Crossing and reversing risks leaving the fader farther away
            // if the crossing read fails. Account for clipping at either rail.
            let delta = goingUp ? Double(detentRawStep) : -Double(detentRawStep)
            let following = min(range.max, max(range.min, next + delta))
            if headerVolume, next == cur + delta, abs(next - targetRaw) >= 0.5,
               abs(next - targetRaw) < abs(following - targetRaw) {
                // An absolute write aims at the target from either position.
                // Resume nudging only at the confirmed farther position or
                // one fine step from there.
                guard next.rounded() != targetRaw.rounded() else { break }
                guard let moved = moveTowardTarget(from: next, previousDetent: cur) else {
                    finishWithFineSteps = false
                    break
                }
                guard moved == cur || moved == cur + (goingUp ? 1 : -1) else { break }
                next = moved
            }
            if next == cur { stagnant += 1; if stagnant >= 2 { break } } else { stagnant = 0 }
            current = next
        }

        while finishWithFineSteps, fineSteps < maxFineSteps,
              let cur = readSlider(), cur.rounded() != targetRaw.rounded() {
            guard moveTowardTarget(from: cur) != nil else { break }
        }

        // Retried too, and for the same reason. This read is what decides State A versus State B:
        // a write that landed correctly and then failed its ONE verification read is reported as
        // unverified, which is honest about the read and wrong about the write. Measured after the
        // loop was fixed — a run that reached its target still came back State B here.
        // The raw value, the public value and the verdict come from ONE settled sample. A sample is
        // ONE slider read and the public value is derived from that same reading, so the two cannot
        // describe different positions. Two consecutive samples one poll step apart must agree on
        // the raw reading before it is believed, so a value passing through the target on its way
        // elsewhere cannot be reported as landed.
        typealias FinalSample = (raw: Double?, range: AXValueExtractors.SliderRange?, contract: Double?, owned: Bool)
        var lastSample: FinalSample?
        var finalSample: FinalSample = (nil, nil, nil, true)
        var finalSettled = false
        var samplesTaken = 0
        let settleStart = uptime()
        while true {
            // The value and the range come from one read. The scale the write was computed
            // against was read before actuation; a slider whose range changed since then maps the
            // same raw value to a different public value, so the public value uses THIS sample's
            // range and a sample on another scale cannot be State A (below).
            let observation = observeSlider()
            // Ownership is checked AFTER the read that decides the sample, without reading the
            // value again: a physical strip that left the Mixer while that read was in flight
            // still answered with its last value, and that answer is not evidence about the
            // control that was written. A sample whose control is no longer current has no
            // public value and cannot settle.
            let owned = observation == nil || controlIsCurrent()
            let sample: FinalSample = (
                raw: observation?.raw, range: observation?.range,
                contract: owned
                    ? observation.flatMap { observed in observed.range.flatMap { contract(forRaw: observed.raw, range: $0) } }
                    : nil,
                owned: owned)
            finalSample = sample
            samplesTaken += 1
            if let last = lastSample, sample.raw != nil, last.raw == sample.raw,
               sameScale(last.range, sample.range), sample.contract != nil, last.contract != nil {
                finalSettled = true
                break
            }
            lastSample = sample
            // At least two samples are always taken; after that the old 25 ms bound applies.
            if samplesTaken >= 2, uptime() - settleStart >= 0.025 { break }
            sleepMicros(2_000)
        }
        // When the final reads gave no value at all, the range alone may still read. It says whether
        // the slider is still on the scale the write was computed for, which is what the fine
        // phase's own reads need before they may be believed.
        var scaleWitness: AXValueExtractors.SliderRange?
        if finalSample.raw == nil, physical == nil || controlIsCurrent(),
           let read = AXValueExtractors.extractSliderRange(slider, runtime: runtime.ax),
           read.min.isFinite, read.max.isFinite {
            scaleWitness = read
        }
        let evidenceRange = finalSample.raw != nil ? finalSample.range : scaleWitness
        // The raw target and every attainment or movement judgment are on the scale the write was
        // computed for. They are asserted only from a SETTLED, owned sample on that scale; on another
        // scale, with a range that is missing or unusable, with a control that is gone, or with a
        // sample that did not settle, the live raw position and the old raw target say nothing about
        // the write and the flags are false.
        let scaleComparable = sameScale(evidenceRange, range)
        let attainmentValid = finalSettled && finalSample.contract != nil && sameScale(finalSample.range, range)
        // A range that read, is usable and differs from the one the write was computed for.
        let scaleChanged = usable(evidenceRange) && !scaleComparable
        // A sample that was read and owned but has no public value: no usable finite range.
        let rangeUnusable = finalSample.raw != nil && finalSample.owned && finalSample.contract == nil
        let observedRaw = finalSample.raw
        let observedAfter = finalSample.contract
        if physical != nil, steps == 0, fineSteps == 0, !controlIsCurrent() {
            return .error(HonestContract.encodeStateC(error: .staleTargetReference,
                hint: "The referenced physical control changed before actuation; nothing was written.",
                extras: ["operation": operation, "write_attempted": false]))
        }
        // The fine write is judged on a settled final sample. When the final reads gave no value,
        // the fine phase's own read is the only witness left, and it is believed only while the
        // range still reads as the write's own scale and the control is still the one written.
        var fineWriteMovedAway = false
        if let from = lastFineWriteFrom {
            if let raw = observedRaw {
                fineWriteMovedAway = attainmentValid && abs(raw - targetRaw) > abs(from - targetRaw)
            } else {
                fineWriteMovedAway = fineWriteReadMovingAway && scaleComparable
            }
        }
        // One detent is ~10 raw units; "verified" means we converged to the
        // nearest AX-representable detent (within ~half a detent of target).
        let convergedToNearestDetent = attainmentValid && (observedRaw.map { abs($0 - targetRaw) <= 6.0 } ?? false)

        var baseExtras: [String: Any] = [
            "operation": operation,
            positionKey: position,
            "control": label,
            "requested": value,
            "target_identity": targetIdentity,
            "observed_before": observedBefore ?? NSNull(),
            "observed_after": observedAfter ?? NSNull(),
            "observed": observedAfter ?? NSNull(),
            "observed_raw": observedRaw ?? NSNull(),
            "target_raw": targetRaw,
            "detent_raw_step": detentRawStep,
            "verify_source": "ax_slider",
            "write_method": "ax_increment_decrement",
            "nudge_steps": steps,
            "fine_steps": fineSteps,
            // On a normalized slider rounding would call 0.6 and 0.9 one position, so only equality counts.
            "reached_exact": attainmentValid && (observedRaw.map { rawUnitRange ? $0.rounded() == targetRaw.rounded() : $0 == targetRaw } ?? false),
            // #685: `nudge_steps` alone is not checkable — a partial move and a complete one look
            // the same in it. These two are what a caller, a log or an evidence document needs to
            // see that the loop stopped short, without re-reading the fader to find out.
            "detents_to_target": startRaw.map { ((abs(targetRaw - $0) / 10.0) * 100).rounded() / 100 } ?? NSNull(),
            "reached_target": convergedToNearestDetent,
            "quantization_note": "Logic moves this fader in ~10-raw-unit detents, and an AXValue write moved it one raw unit on Logic 12.3.1; reached_exact says whether observed_raw is the whole raw position nearest the request.",
        ]
        // The scale details belong to every non-A exit, the fine-write exit included. Only finite
        // numbers are ever put in the receipt: a bound that did not read finite is `null`.
        if scaleChanged || rangeUnusable {
            baseExtras["range_at_write"] = ["min": range.min, "max": range.max]
            baseExtras["range_observed"] = evidenceRange.map { ["min": $0.min, "max": $0.max] as [String: Any] } ?? NSNull()
            if scaleChanged {
                baseExtras["range_changed"] = true
                baseExtras["reason_detail"] = "The slider's range was not the one the write was computed against when it was verified; observed is computed from the live range, nothing is asserted about reaching the target, and the write is not confirmed."
            } else {
                baseExtras["range_unusable"] = true
                baseExtras["reason_detail"] = "The slider's range did not read as finite bounds when the write was verified, so no public value is reported and the write is not confirmed."
            }
        }
        if fineWriteMovedAway {
            baseExtras["reason_detail"] = observedRaw == nil
                ? "An AXValue write was read moving the slider further from the target, and the fine phase stopped there without restoring it; the final read failed, so observed_raw is unknown."
                : "An AXValue write moved the slider further from the target, and the fine phase stopped there without restoring it; observed_raw is where it was left."
            return .success(HonestContract.encodeStateB(reason: .readbackMismatch, extras: baseExtras))
        }
        if convergedToNearestDetent, finalSettled, !scaleChanged, let actual = observedAfter {
            baseExtras["observed"] = actual
            return .success(HonestContract.encodeStateA(extras: baseExtras))
        }
        return .success(HonestContract.encodeStateB(
            reason: observedAfter == nil ? .readbackUnavailable : .readbackMismatch,
            extras: baseExtras.merging(["settled_sample": finalSettled]) { _, new in new }
        ))
    }

}
