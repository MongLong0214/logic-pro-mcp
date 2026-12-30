import ApplicationServices
import Foundation

/// Plug-in operations retain an Arrange header or a physical Mixer strip.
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
        var physical: AXMixerStripBinding.Binding? = nil
    }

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

    /// Keep the reference's physical receiver for the entire operation. A redraw
    /// may leave the same name and position on a different element.
    static func resolvePluginTarget(
        track: Int, mixer: AXUIElement, runtime: AXLogicProElements.Runtime,
        onRefusal: ((String) -> Void)? = nil,
        onRefusalHeaderIndex: ((Int) -> Void)? = nil
    ) -> Binding? {
        guard let held = AXMixerStripBinding.current else {
            return resolve(track: track, mixer: mixer, runtime: runtime, onRefusal: onRefusal,
                           onRefusalHeaderIndex: onRefusalHeaderIndex)
        }
        return physicalTarget(held, index: track, mixer: mixer, runtime: runtime, onRefusal: onRefusal)
    }

    private static func physicalTarget(
        _ held: AXMixerStripBinding.Binding, index track: Int, mixer: AXUIElement,
        runtime: AXLogicProElements.Runtime, onRefusal: ((String) -> Void)? = nil
    ) -> Binding? {
        guard CFEqual(held.mixer, mixer), held.currentIndex(runtime: runtime) == track else {
            onRefusal?("strip_reference_not_current"); return nil
        }
        let window = held.window
        let failures = AXPluginInstanceIdentity.FailedReads()
        let ax = AXPluginInstanceIdentity.noting(failures, over: runtime.ax)
        guard let enumeration = AXLogicProElements.stripEnumeration(in: mixer, runtime: ax),
              enumeration.unreadableChildren == 0, !failures.any else {
            onRefusal?("mixer_strips_unavailable"); return nil
        }
        let names = AXMixerStripBinding.stripLabels(enumeration.strips, runtime: runtime.ax)
        guard names.count == enumeration.strips.count, names.indices.contains(track),
              CFEqual(enumeration.strips[track], held.strip) else {
            onRefusal?("strip_name_unavailable"); return nil
        }
        let name = names[track]
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, names.filter({ $0.trimmingCharacters(in: .whitespacesAndNewlines) == title }).count == 1 else {
            onRefusal?("strip_name_not_unique"); return nil
        }
        // No Arrange selection is needed. The slot's own open control and
        // the editor title must agree with this unique Mixer strip.
        return Binding(trackIndex: track, trackName: name, mixerStripIndex: track,
                       ambiguousEditorTitle: false, window: window, header: held.strip, mixer: mixer, strip: held.strip, physical: held)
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
        let resolved: Binding?
        if let held = original.physical {
            resolved = physicalTarget(held, index: original.mixerStripIndex, mixer: original.mixer, runtime: runtime)
        } else {
            resolved = resolve(track: original.trackIndex, mixer: original.mixer, runtime: runtime)
        }
        guard let fresh = resolved,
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
