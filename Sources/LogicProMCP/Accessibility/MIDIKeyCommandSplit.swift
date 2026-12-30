@preconcurrency import ApplicationServices
import Foundation

/// A selection-relative split. Restrict the first binding to boundaries that both
/// the control bar and AXHelp can describe exactly, including after the split.
struct MIDIKeyCommandSplit: Equatable, Sendable {
    // A configured server never falls through to the menu, even on invalid configuration.
    static let configuredProject = ProcessInfo.processInfo.environment["LOGIC_PRO_MCP_MIDI_SPLIT_PROJECT"]

    static func validProject(_ path: String) -> Bool {
        path.hasPrefix("/") && path.hasSuffix(".logicx") && URL(fileURLWithPath: path).standardizedFileURL.path == path
    }

    typealias Region = RegionScene.Region
    let target: Region
    let others: [Region]
    let start: Int, cut: Int, end: Int

    private static func bars(_ region: Region) -> (Int, Int)? {
        let text = region.help.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        // Logic appends Quick Help after the first sentence (December English census).
        guard let match = text.prefixMatch(of: /Region starts at ([0-9]+) bars? and ends at ([0-9]+) bars? ?, MIDI region(?:\.|$)/),
              let start = Int(match.1), let end = Int(match.2), start > 0, start < end else { return nil }
        return (start, end)
    }

    init?(scene: RegionScene, position: String) {
        guard scene.selected.count == 1, let target = scene.selected.first, !target.name.isEmpty,
              scene.regions.filter({ $0 == target }).count == 1,
              let (start, end) = Self.bars(target), let first = position.split(separator: ".").first,
              let cut = Int(first), position == "\(cut).1.1.1", start < cut, cut < end else { return nil }
        self.target = target
        self.others = scene.regions.filter { $0 != target }.sorted()
        self.start = start
        self.cut = cut
        self.end = end
    }

    func matches(_ regions: [Region]) -> Bool {
        guard regions.count == others.count + 2 else { return false }
        let added = RegionScene.subtract(others, from: regions)
        guard added.count == 2, added.allSatisfy({ $0.track == target.track && $0.name == target.name }) else {
            return false
        }
        let halves = added.compactMap(Self.bars).sorted { $0.0 < $1.0 }
        return halves.count == 2 && halves[0] == (start, cut) && halves[1] == (cut, end)
    }

    static func tracksFocused(project: String, runtime: AXLogicProElements.Runtime) -> Bool {
        let ax = runtime.ax
        guard let app = AXLogicProElements.appRoot(runtime: runtime),
              let window = AXLogicProElements.mainWindow(runtime: runtime),
              let focused: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedWindowAttribute, runtime: ax),
              CFEqual(window, focused),
              let document: String = AXHelpers.getAttribute(window, kAXDocumentAttribute, runtime: ax),
              let url = URL(string: document), url.isFileURL, (url.host ?? "").isEmpty,
              url.path == project,
              !AXLogicProElements.dialogPresenceDecision(runtime: runtime).reason.isBlocked,
              case .success(let content) = AccessibilityChannel.trackContent(in: window, runtime: runtime),
              AXLocalePolicy.trackContentExplicit.containsNormalized(AXHelpers.getDescription(content, runtime: ax) ?? ""),
              let scroll: AXUIElement = AXHelpers.getAttribute(content, kAXParentAttribute, runtime: ax),
              AXHelpers.getRole(scroll, runtime: ax) == kAXScrollAreaRole as String,
              let focus: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute, runtime: ax)
        else { return false }
        var node = scroll
        for _ in 0..<6 {
            guard let parent: AXUIElement = AXHelpers.getAttribute(node, kAXParentAttribute, runtime: ax),
                  let role = AXHelpers.getRole(parent, runtime: ax) else { return false }
            if role == kAXGroupRole as String { return CFEqual(parent, focus) }
            guard role == kAXSplitGroupRole as String else { return false }
            node = parent
        }
        return false
    }

    // Enumeration reports the nearest header. A gap or overlapping rows cannot
    // identify a track, so require actual containment in one measured row.
    static func scene(_ runtime: AXLogicProElements.Runtime) -> RegionScene? {
        guard let window = AXLogicProElements.mainWindow(runtime: runtime),
              case .read(let headers) = AXLogicProElements.allTrackHeadersVerifiedRead(
                in: window, runtime: runtime, requiringUniqueRail: true),
              case .success(let read) = AccessibilityChannel.enumerateRegionItems(
                runtime: runtime, requiringCompleteTraversal: true, requiringWholePage: true, keepingOutOfView: true, in: window),
              read.coversWholePopulation, headers.count == read.trackHeaderCount else { return nil }
        func range(_ element: AXUIElement) -> Range<CGFloat>? {
            guard let point = AXHelpers.getPosition(element, runtime: runtime.ax),
                  let size = AXHelpers.getSize(element, runtime: runtime.ax),
                  point.y.isFinite, size.height > 0, (point.y + size.height).isFinite else { return nil }
            return point.y..<(point.y + size.height)
        }
        let rows = headers.compactMap(range)
        guard rows.count == headers.count else { return nil }
        var regions: [Region] = [], selected: [Region] = []
        for entry in read.regions {
            guard let help = entry.info.rawHelp, !entry.info.name.isEmpty,
                  let bounds = range(entry.item),
                  let flag = AccessibilityChannel.regionSelectionFlag(entry.item, runtime: runtime.ax) else { return nil }
            let center = (bounds.lowerBound + bounds.upperBound) / 2
            guard rows.indices.filter({ rows[$0].contains(center) }) == [entry.info.trackIndex] else { return nil }
            let region = Region(track: entry.info.trackIndex, name: entry.info.name, help: help)
            regions.append(region)
            if flag { selected.append(region) }
        }
        return RegionScene(regions: regions, selected: selected)
    }

    private enum ReadFailure: String, Error {
        case ownership, observation, projectOrFocus = "project_or_focus"
        case population, controlBar = "control_bar", playhead, focusChanged = "focus_changed"
    }

    static func run(
        project: String, router: ChannelRouter,
        observation: (@Sendable () -> (RegionScene, String)?)? = nil
    ) async -> ChannelResult {
        func failure(_ attempted: Bool, _ stage: String) -> ChannelResult {
            let extras: [String: Any] = [
                "operation": "edit.split", "stage": stage, "write_attempted": attempted, "terminal": true,
                "terminal_scope": "mcp_request_only", "fallback_unsafe": true, "safe_to_retry": false,
            ]
            if attempted {
                return .error(HonestContract.encodeStateB(reason: .readbackMismatch, extras: extras))
            }
            return .notSent(HonestContract.encodeStateC(error: .unsupportedState,
                hint: "Need fresh Split Learn, matching project, Tracks group focus, one MIDI region and stopped whole-bar playhead.",
                extras: extras))
        }
        guard let context = OperationTraceContext.current, context.mutationGateAcquired,
              let channel = await router.learnChannel(), let pid = await channel.bindingPID() else { return failure(false, "channel") }
        @Sendable func permitted() -> Bool {
            !Task.isCancelled && context.ownsGate() && !context.cancellationRequested()
                && (context.deadline.map { ContinuousClock.now < $0 } ?? true)
        }
        @Sendable func read() async -> Result<(RegionScene, String), ReadFailure> {
            guard permitted(), await router.ownsLearnChannel(channel), await channel.bindingPID() == pid else {
                return .failure(.ownership)
            }
            if let observation {
                guard let value = observation() else { return .failure(.observation) }
                return .success(value)
            }
            return await BlockingWork.run {
                let runtime = AXLogicProElements.Runtime.production.stopping(when: { !permitted() })
                guard tracksFocused(project: project, runtime: runtime) else { return .failure(.projectOrFocus) }
                guard let scene = Self.scene(runtime) else { return .failure(.population) }
                guard AXLogicProElements.getControlBar(runtime: runtime) != nil else { return .failure(.controlBar) }
                guard let position = AccessibilityChannel.RegionPlayhead.live(runtime).position() else {
                    return .failure(.playhead)
                }
                guard tracksFocused(project: project, runtime: runtime) else { return .failure(.focusChanged) }
                return .success((scene, position))
            }
        }
        let scene: RegionScene, position: String
        switch await read() {
        case .failure(let reason): return failure(false, reason.rawValue)
        case .success(let value): (scene, position) = value
        }
        guard let plan = Self(scene: scene, position: position) else {
            return failure(false, position.split(separator: ".").count == 4 ? "region_target" : "position_precision")
        }
        guard let sent = await channel.sendSplit(pid: pid, authorized: {
            guard case .success(let (current, now)) = await read(), Self(scene: current, position: now) == plan,
                  await router.ownsLearnChannel(channel) else { return false }
            return permitted()
        }) else { return failure(false, "binding_or_revalidation") }
        guard sent.isSuccess else { return sent }
        for _ in 0..<12 {
            try? await Task.sleep(for: .milliseconds(80))
            guard case .success(let (after, now)) = await read(), now == position else { break }
            if plan.matches(after.regions) {
                guard await router.ownsLearnChannel(channel),
                      await channel.confirmSplit(pid: pid, authorized: permitted) else { break }
                return .success(HonestContract.encodeStateA(extras: [
                    "operation": "edit.split", "via": "midi_key_commands", "track": plan.target.track,
                    "region": plan.target.name, "split_bar": plan.cut, "start_bar": plan.start,
                    "end_bar": plan.end, "write_attempted": true,
                ]))
            }
            if after.regions.sorted() != scene.regions.sorted() { break }
        }
        await channel.invalidateBinding(operation: MIDIKeyCommandBindingCatalog.split.operation)
        return failure(true, "split_readback")
    }
}
