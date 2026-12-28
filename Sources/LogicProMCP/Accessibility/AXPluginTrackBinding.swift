import ApplicationServices
import Foundation

/// Plugin operations address Arrange tracks; Mixer ordinals are observations, never identity.
enum AXPluginTrackBinding {
    struct ProjectObservation: Equatable, Sendable {
        let windowTitle: String
        let filePath: String
    }

    struct Binding: @unchecked Sendable {
        let trackIndex: Int
        let trackName: String
        let mixerStripIndex: Int
        let ambiguousEditorTitle: Bool
        let window: AXUIElement
        let header: AXUIElement
        /// The acquired Mixer surface. A floating and embedded Mixer can expose different AX
        /// elements for the same track; global rediscovery must not switch between them mid-write.
        let mixer: AXUIElement
        let strip: AXUIElement
    }

    /// The track index the plug-in surface uses for the project's main output strip (`strip: "stereo_out"`).
    /// The output strip has no Arrange track, so it is bound by its strip name instead. Only
    /// `resolvePluginTarget` knows this number: for `resolve`, and so for every `logic_mixer` command, it is
    /// an index no project has (`track_index_absent`).
    static let outputStripTrack = 99_999

    static func resolve(
        track: Int, mixer: AXUIElement, runtime: AXLogicProElements.Runtime,
        onRefusal: ((String) -> Void)? = nil,
        onRefusalHeaderIndex: ((Int) -> Void)? = nil
    ) -> Binding? {
        guard track >= 0 else { onRefusal?("invalid_track_index"); return nil }
        let windowRead = AXLogicProElements.arrangeWindowVerifiedRead(runtime: runtime)
        guard case .found(let window) = windowRead else {
            if case .unreadable(let stage, let status) = windowRead {
                onRefusal?("arrange_window_unavailable/\(stage)/\(status)")
            } else { onRefusal?("arrange_window_unavailable") }
            return nil
        }
        let headerRead = AXLogicProElements.allTrackHeadersVerifiedRead(in: window, runtime: runtime)
        guard case .read(let headers) = headerRead else {
            if case .unreadable(let stage, let status) = headerRead {
                onRefusal?("arrange_headers_unavailable/\(stage)/\(status)")
            } else { onRefusal?("arrange_headers_unavailable") }
            return nil
        }
        guard track < headers.count else { onRefusal?("track_index_absent"); return nil }

        var headerNames: [String] = []
        for (headerIndex, header) in headers.enumerated() {
            let nameRead = AXValueExtractors.extractTrackNameResult(
                from: header, runtime: runtime.ax
            )
            guard case .success(.some(let name)) = nameRead else {
                onRefusalHeaderIndex?(headerIndex)
                if case .failure(let error) = nameRead {
                    onRefusal?("arrange_name_unavailable/\(error.diagnosticLabel)")
                } else { onRefusal?("arrange_name_unavailable") }
                return nil
            }
            headerNames.append(name)
        }
        let name = headerNames[track]
        guard headerNames.filter({ $0.utf8.elementsEqual(name.utf8) }).count == 1 else {
            onRefusalHeaderIndex?(track)
            onRefusal?("arrange_name_ambiguous"); return nil
        }

        // A host that normalizes an editor title can make another track's
        // window look byte-identical to ours. Use loose equality only to
        // detect such collisions, never to select a strip.
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        func collides(_ other: String) -> Bool {
            !other.utf8.elementsEqual(name.utf8)
                && other.trimmingCharacters(in: .whitespacesAndNewlines) == title
        }
        var ambiguousTitle = headerNames.contains(where: collides)

        // Reuse the existing noting seam so legacy role reads in stripEnumeration cannot turn
        // an AX failure into an absent sibling and thereby hide a duplicate target name.
        let failures = AXPluginInstanceIdentity.FailedReads()
        let ax = AXPluginInstanceIdentity.noting(failures, over: runtime.ax)
        guard let enumeration = AXLogicProElements.stripEnumeration(in: mixer, runtime: ax),
              enumeration.unreadableChildren == 0, !failures.any else {
            onRefusal?("mixer_strips_unavailable"); return nil
        }
        var matching: [(Int, AXUIElement)] = []
        for (index, strip) in enumeration.strips.enumerated() {
            let nameRead = AXPluginInstanceIdentity.stripNameResult(
                strip, runtime: runtime.ax
            )
            guard case .success(.some(let stripName)) = nameRead else {
                if case .failure(let error) = nameRead {
                    onRefusal?("strip_name_unavailable/\(error.diagnosticLabel)")
                } else { onRefusal?("strip_name_unavailable") }
                return nil
            }
            if stripName.utf8.elementsEqual(name.utf8) { matching.append((index, strip)) }
            if collides(stripName) { ambiguousTitle = true }
        }
        guard matching.count == 1 else { onRefusal?("strip_name_not_unique"); return nil }
        return Binding(trackIndex: track, trackName: name, mixerStripIndex: matching[0].0,
                       ambiguousEditorTitle: ambiguousTitle,
                       window: window, header: headers[track], mixer: mixer, strip: matching[0].1)
    }

    /// The target of a plug-in read or parameter write: an Arrange track, or the main output strip.
    static func resolvePluginTarget(
        track: Int, mixer: AXUIElement, runtime: AXLogicProElements.Runtime,
        onRefusal: ((String) -> Void)? = nil,
        onRefusalHeaderIndex: ((Int) -> Void)? = nil
    ) -> Binding? {
        track == outputStripTrack
            ? resolveOutputStrip(mixer: mixer, runtime: runtime, onRefusal: onRefusal)
            : resolve(track: track, mixer: mixer, runtime: runtime, onRefusal: onRefusal,
                      onRefusalHeaderIndex: onRefusalHeaderIndex)
    }

    /// The Mixer strip a request means: the one its `mix_` reference holds, else the one whose name
    /// is the name of Arrange track `track`. A strip's position is reported, never used to find it:
    /// All view puts other channels between the tracks and a type filter leaves strips out.
    static func requestedStrip(
        track: Int, mixer: AXUIElement, runtime: AXLogicProElements.Runtime,
        onRefusal: ((String) -> Void)? = nil
    ) -> (index: Int, strip: AXUIElement)? {
        guard let held = AXMixerStripBinding.current else {
            return resolve(track: track, mixer: mixer, runtime: runtime, onRefusal: onRefusal)
                .map { ($0.mixerStripIndex, $0.strip) }
        }
        guard CFEqual(held.mixer, mixer), let index = held.currentIndex(runtime: runtime) else {
            onRefusal?("strip_reference_not_current"); return nil
        }
        return (index, held.strip)
    }

    static let unprovedStripHint = "the Mixer strip of this track could not be proved: the Mixer must show the "
        + "names of its strips, and this track's name must be the only one of its kind among the tracks and among the "
        + "strips. Pass the strip's mix_ target_ref instead; nothing was pressed"

    /// The main output strip, bound by its strip name AND its shape: no input slot, no output slot and no Send
    /// slot (an Aux or track strip named `Stereo Out` has all three or some of them). `header` holds the strip
    /// itself (there is no Arrange header). Any other strip or track carrying the same name is a refusal, not a
    /// flag: an editor window titled after it could then be another strip's.
    static func resolveOutputStrip(
        mixer: AXUIElement, runtime: AXLogicProElements.Runtime, onRefusal: ((String) -> Void)? = nil
    ) -> Binding? {
        let windowRead = AXLogicProElements.arrangeWindowVerifiedRead(runtime: runtime)
        guard case .found(let window) = windowRead else { onRefusal?("arrange_window_unavailable"); return nil }
        let failures = AXPluginInstanceIdentity.FailedReads()
        let ax = AXPluginInstanceIdentity.noting(failures, over: runtime.ax)
        guard let enumeration = AXLogicProElements.stripEnumeration(in: mixer, runtime: ax),
              enumeration.unreadableChildren == 0, !failures.any else {
            onRefusal?("mixer_strips_unavailable"); return nil
        }
        var matching: [(Int, AXUIElement, String)] = []
        var names: [String] = []
        for (index, strip) in enumeration.strips.enumerated() {
            guard case .success(.some(let stripName)) = AXPluginInstanceIdentity.stripNameResult(strip, runtime: runtime.ax) else {
                onRefusal?("strip_name_unavailable"); return nil
            }
            names.append(stripName)
            if stripName == AXLocalePolicy.outputStripName { matching.append((index, strip, stripName)) }
        }
        guard !matching.isEmpty else { onRefusal?("output_strip_absent"); return nil }
        guard matching.count == 1 else { onRefusal?("output_strip_not_unique"); return nil }
        let (stripIndex, strip, name) = matching[0]
        guard isOutputStripShape(strip, runtime: runtime.ax) else { onRefusal?("output_strip_shape_unproven"); return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard names.filter({ $0.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed }).count == 1 else {
            onRefusal?("output_strip_name_shared"); return nil
        }
        guard case .read(let headers) = AXLogicProElements.allTrackHeadersVerifiedRead(in: window, runtime: runtime) else {
            onRefusal?("arrange_headers_unavailable"); return nil
        }
        for header in headers {
            guard case .success(.some(let trackName)) = AXValueExtractors.extractTrackNameResult(
                from: header, runtime: runtime.ax) else { onRefusal?("arrange_name_unavailable"); return nil }
            if trackName.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed {
                onRefusal?("output_strip_name_shared"); return nil
            }
        }
        return Binding(trackIndex: outputStripTrack, trackName: name, mixerStripIndex: stripIndex,
                       ambiguousEditorTitle: false, window: window, header: strip, mixer: mixer, strip: strip)
    }

    /// Logic 13.0 (fr-FR, 2026-12-20): the Stereo Out strip reads no input slot, no output slot and an empty
    /// Send census; an Aux reads a Bus input, an output and Send slots; a track strip at least an output.
    /// Every one of the three reads must positively answer "none"; an unreadable one refuses.
    static func isOutputStripShape(_ strip: AXUIElement, runtime: AXHelpers.Runtime) -> Bool {
        AXLogicProElements.inputSlotReading(in: strip, runtime: runtime) == .noSlot
            && AXLogicProElements.outputSlotReading(in: strip, runtime: runtime) == .noSlot
            && AXLogicProElements.sendSlotObservations(in: strip, runtime: runtime) == []
    }

    /// The acquired Mixer's owning window, not whichever Mixer a global search currently finds.
    /// Only structural AXWindow absence permits the bounded parent fallback; unread ownership
    /// never becomes permission to raise a different window. The owner must still be in AXWindows.
    static func owningWindow(_ binding: Binding, runtime: AXLogicProElements.Runtime) -> AXUIElement? {
        func liveWindow(_ candidate: AXUIElement) -> AXUIElement? {
            guard case .success(.some(let role)) = AXHelpers.getAttributeResult(
                candidate, kAXRoleAttribute as String, runtime: runtime.ax
            ) as Result<String?, AXHelpers.AXStatusError>, role == kAXWindowRole as String,
                  let app = AXLogicProElements.appRoot(runtime: runtime),
                  case .success(.elements(let windows)) = AXHelpers.getAXUIElementArrayRead(
                    app, kAXWindowsAttribute as String, runtime: runtime.ax
                  ),
                  windows.allSatisfy({ CFGetTypeID($0) == AXUIElementGetTypeID() }),
                  windows.contains(where: { CFEqual($0, candidate) }) else { return nil }
            return candidate
        }

        switch AXHelpers.getAttributeResult(binding.mixer, kAXWindowAttribute as String, runtime: runtime.ax)
            as Result<AnyObject?, AXHelpers.AXStatusError> {
        case .success(.some(let value)):
            guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return liveWindow(unsafeBitCast(value, to: AXUIElement.self))
        case .success(.none): break
        case .failure(let error) where error.isDefinitiveAbsence: break
        case .failure: return nil
        }

        var child = binding.mixer
        var visited = [child]
        for _ in 0..<16 {
            guard case .success(.some(let parent)) = AXHelpers.getAttributeResult(
                child, kAXParentAttribute as String, runtime: runtime.ax
            ) as Result<AXUIElement?, AXHelpers.AXStatusError>,
                  !visited.contains(where: { CFEqual($0, parent) }),
                  case .success(.some(let role)) = AXHelpers.getAttributeResult(
                    parent, kAXRoleAttribute as String, runtime: runtime.ax
                  ) as Result<String?, AXHelpers.AXStatusError>, !role.isEmpty else { return nil }
            if role == kAXWindowRole as String { return liveWindow(parent) }
            visited.append(parent)
            child = parent
        }
        return nil
    }

    /// Re-resolve uniquely at use time. The same strip may move, but a replacement at the old
    /// ordinal (even with the same name) is not the acquired target.
    static func isStable(
        _ original: Binding, requiringEditorIdentity: Bool = false, runtime: AXLogicProElements.Runtime
    ) -> Bool {
        guard let fresh = resolvePluginTarget(track: original.trackIndex, mixer: original.mixer, runtime: runtime),
              fresh.trackName.utf8.elementsEqual(original.trackName.utf8),
              !requiringEditorIdentity || (!original.ambiguousEditorTitle && !fresh.ambiguousEditorTitle),
              CFEqual(fresh.window, original.window),
              CFEqual(fresh.header, original.header), CFEqual(fresh.strip, original.strip) else { return false }
        return true
    }

    /// A project identity is publishable only when the retained Arrange target and acquired
    /// Mixer still agree on one live document. This prevents a window switch from combining
    /// one project's insert census with another project's title/path.
    static func projectObservation(
        _ binding: Binding,
        runtime: AXLogicProElements.Runtime
    ) -> ProjectObservation? {
        guard isStable(binding, runtime: runtime),
              let mixerWindow = owningWindow(binding, runtime: runtime),
              let arrange = projectObservation(ofArrangeWindow: binding.window, runtime: runtime),
              let mixerPath = documentPath(mixerWindow, runtime: runtime),
              arrange.filePath.utf8.elementsEqual(mixerPath.utf8) else { return nil }
        return arrange
    }

    /// The document one Arrange window shows: its title and bundle path.
    static func projectObservation(
        ofArrangeWindow window: AXUIElement,
        runtime: AXLogicProElements.Runtime
    ) -> ProjectObservation? {
        guard let path = documentPath(window, runtime: runtime),
              case .success(.some(let title)) = AXHelpers.getAttributeResult(
                window,
                kAXTitleAttribute as String,
                runtime: runtime.ax
              ) as Result<String?, AXHelpers.AXStatusError>,
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return ProjectObservation(windowTitle: title, filePath: path)
    }

    private static func documentPath(_ window: AXUIElement, runtime: AXLogicProElements.Runtime) -> String? {
        guard case .success(.some(let document)) = AXLogicProElements.projectPickerDocumentRead(
            window,
            runtime: runtime
        ),
              let url = URL(string: document),
              url.isFileURL,
              url.host == nil || url.host == "" || url.host == "localhost" else { return nil }
        return ProjectReferenceIssuance.canonicalObservedProjectPath(url.path)
    }

    /// Allow transient AX observations after selection to settle, never reacquiring a different
    /// target or Mixer. Every successful poll must still match the original name and CF identities.
    static func waitUntilStable(
        _ original: Binding, runtime: AXLogicProElements.Runtime,
        timeoutMs: Int = 1_200, intervalMs: Int = 100
    ) async -> Bool {
        guard timeoutMs > 0, intervalMs > 0 else { return false }
        var settle = SettleBudget(timeoutMs: timeoutMs, intervalMs: intervalMs)
        repeat {
            guard !Task.isCancelled else { return false }
            if isStable(original, runtime: runtime) { return !Task.isCancelled }
            guard settle.another() else { return false }
            do {
                try await Task.sleep(for: .milliseconds(intervalMs))
            } catch {
                return false
            }
        } while true
    }
}
