@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// #1606: live on Logic 13 (40 tracks) a sort call took 14.49 s, 2.7 s of it its own work; the
/// background poller's Mixer walk (7.7 s in `collectMixerAreaCandidates`) held `AccessibilityChannel`
/// while the operation waited. A user operation never waits behind background polling, and one
/// Mixer discovery does not walk every strip's controls.
@Suite("#1606 poller yields to operations", .serialized, .timeLimit(.minutes(1)))
struct Issue1606PollerYieldsToOperationsTests {
    final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var stripsRead = 0
        private var atOperation: Int?
        private var midWalk = false
        func strip() { lock.withLock { stripsRead += 1 } }
        var strips: Int { lock.withLock { stripsRead } }
        func operationRan() { lock.withLock { if midWalk, atOperation == nil { atOperation = stripsRead } } }
        var stripsBeforeOperation: Int? { lock.withLock { atOperation } }
        func enterMidWalk() { lock.withLock { midWalk = true } }
        var isMidWalk: Bool { lock.withLock { midWalk } }
    }

    final class ChannelRef: @unchecked Sendable { var channel: AccessibilityChannel? }

    static let strips = 40

    @Test("an operation dispatched mid Mixer walk runs after at most one more strip, not the whole walk")
    func operationDoesNotWaitForTheWalk() async throws {
        let box = Box()
        let ref = ChannelRef()
        let channel = AccessibilityChannel(runtime: .init(
            isTrusted: { true }, isLogicProRunning: { true }, appRoot: { nil },
            transportState: { box.operationRan(); return .success("{}") },
            toggleTransportButton: { _ in .error("n/a") }, setTempo: { _ in .error("n/a") },
            setCycleRange: { _ in .error("n/a") }, tracks: { .success("[]") },
            trackStates: { [TrackState(id: 0, name: "A", type: .audio)] },
            selectedTrack: { .error("n/a") }, selectTrack: { _ in .error("n/a") },
            setTrackToggle: { _, _ in .error("n/a") }, renameTrack: { _ in .error("n/a") },
            mixerState: { .success("[]") },
            mixerStates: { stop in
                // A Mixer walk that asks its stop between strips, as the production reader does.
                // At strip 5 a user operation is dispatched; the walk continues only once that
                // operation is queued on the actor (counted, not timed).
                for index in 0..<Self.strips {
                    if stop() { return (nil, true) }
                    box.strip()
                    if index == 4 {
                        box.enterMidWalk()
                        var spins = 0
                        while ref.channel?.hasWaitingOperation != true, spins < 50_000_000 {
                            spins += 1
                            sched_yield()
                        }
                    }
                }
                return ([], false)
            },
            channelStrip: { _ in .error("n/a") }, setMixerValue: { _, _ in .error("n/a") },
            projectInfo: { .success(#"{"name":"F","lastUpdated":"1970-01-01T00:00:00Z","filePath":"/tmp/f.logicx"}"#) },
            markers: { .success("[]") }
        ))
        ref.channel = channel
        let (loopEnded, endLoop) = AsyncStream<Void>.makeStream()
        let poller = StatePoller(
            axChannel: channel, cache: StateCache(),
            runtime: StatePoller.Runtime(
                hasVisibleWindow: { true }, dialogPresent: { false },
                sleep: { _ in endLoop.finish(); throw CancellationError() },
                blockingDialogInfo: { nil },
                projectFileReader: .init(currentDocumentPath: { nil }, now: Date.init,
                    readPlistData: { _ in nil }, mtime: { _ in nil }, sleep: { _ in }),
                keyboardFocus: { .notTextEditing }
            ),
            postPoll: { _, _ in true }
        )
        await poller.start()
        var spins = 0
        while !box.isMidWalk, spins < 5_000_000 { spins += 1; await Task.yield() }
        #expect(box.isMidWalk, "the poll never reached the Mixer walk")
        _ = await channel.execute(operation: "transport.get_state", params: [:])
        for await _ in loopEnded {}
        await poller.stop()

        let waited = try #require(box.stripsBeforeOperation)
        #expect(waited <= 6, "the operation waited for \(waited) of \(Self.strips) strips")
        #expect(!channel.hasWaitingOperation)
    }

    /// Logic 12.3+/13 shape, nested below the shallow pass's depth: window > split > group >
    /// Mixer owner > Mixer area > strips, each strip holding `controlsPerStrip` controls.
    static func mixerFixture(strips: Int, controlsPerStrip: Int, extraGroups: Int = 0)
        -> (window: AXUIElement, runtime: AXLogicProElements.Runtime, reads: Reads)
    {
        let b = FakeAXRuntimeBuilder()
        var next = 1_606_000
        func make(_ role: String, _ desc: String? = nil) -> AXUIElement {
            next += 1
            let e = b.element(next)
            b.setRole(e, role)
            if let desc { b.setAttribute(e, kAXDescriptionAttribute as String, desc) }
            b.setChildren(e, [])
            return e
        }
        let window = make(kAXWindowRole as String)
        let split = make(kAXSplitGroupRole as String)
        let group = make(kAXGroupRole as String)
        let owner = make(kAXGroupRole as String, "Mixer")
        let area = make("AXLayoutArea", "Mixer")
        var stripElements: [AXUIElement] = []
        for _ in 0..<strips {
            let strip = make(kAXLayoutItemRole as String)
            var controls: [AXUIElement] = []
            for _ in 0..<controlsPerStrip {
                let box = make(kAXGroupRole as String)
                b.setChildren(box, [make(kAXButtonRole as String), make(kAXSliderRole as String)])
                controls.append(box)
            }
            b.setChildren(strip, controls)
            stripElements.append(strip)
        }
        b.setChildren(area, stripElements)
        b.setChildren(owner, [area])
        var nested = owner
        for _ in 0..<extraGroups {
            let wrapper = make(kAXGroupRole as String)
            b.setChildren(wrapper, [nested])
            nested = wrapper
        }
        b.setChildren(group, [nested])
        b.setChildren(split, [group])
        b.setChildren(window, [split])
        let reads = Reads()
        let runtime = b.makeLogicRuntime(
            attributeValueHandler: { _, _ in reads.add(); return nil },
            childrenResultHandler: { _ in reads.add(); return nil },
            setAttributeHandler: nil, performActionHandler: nil
        )
        return (window, runtime, reads)
    }

    final class Reads: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func add() { lock.withLock { value += 1 } }
        var count: Int { lock.withLock { value } }
    }

    @Test("Send ownership checks discover deeper Mixers without growing the native call stack")
    func mixerDiscoveryStackDepth() throws {
        // A Send can recheck membership while the routing popup is held. Compare
        // the same synchronous read site, independent of the test runner's stack.
        var peaks: [Int] = []
        for extra in [0, 6] {
            let f = Self.mixerFixture(strips: 2, controlsPerStrip: 1, extraGroups: extra)
            var peak = 0
            let result = try AXLogicProElements.mixerPopulationAreaLookup(
                in: f.window, runtime: f.runtime, requiresCompleteAbsence: true,
                checking: { peak = max(peak, Thread.callStackReturnAddresses.count) })
            guard case .found = result.lookup else {
                Issue.record("missing nested Mixer"); return
            }
            #expect(result.binding?.path.count == 5 + extra)
            peaks.append(peak)
        }
        #expect(peaks[1] <= peaks[0] + 1)
    }

    @Test("one Mixer discovery costs AX reads independent of each strip's controls", arguments: [40, 100])
    func discoveryDoesNotWalkStripControls(strips: Int) throws {
        var counts: [Int] = []
        for controls in [2, 10] {
            let f = Self.mixerFixture(strips: strips, controlsPerStrip: controls)
            let result = try AXLogicProElements.mixerPopulationAreaLookup(
                in: f.window, runtime: f.runtime, requiresCompleteAbsence: true)
            guard case .found = result.lookup else {
                Issue.record("the Mixer area was not found"); return
            }
            counts.append(f.reads.count)
        }
        print("#1606 discovery reads strips=\(strips) controls=2:\(counts[0]) controls=10:\(counts[1])")
        // Reading strip roles is linear in strips; strip contents add nothing.
        #expect(counts[0] == counts[1], "reads grew with strip contents: \(counts)")
        #expect(counts[1] <= 4 * strips + 64, "reads per discovery: \(counts[1])")
    }

    /// Every non-private instance entry into the actor goes through `admitted`, so a new entry
    /// point cannot make a user operation wait behind a background walk. Lifecycle, the health
    /// probe (never enters the actor) and the test seed are the only exceptions.
    @Test("every non-private AccessibilityChannel entry point goes through admitted")
    func everyEntryPointIsAdmitted() throws {
        let exempt: Set<String> = ["start", "stop", "healthCheck", "seedLastScanForTest", "admitted"]
        let dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../Sources/LogicProMCP/Channels").standardized
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasPrefix("AccessibilityChannel") && $0.hasSuffix(".swift") }
        #expect(files.count > 10)
        var entries: [String] = []
        var violations: [String] = []
        for file in files {
            let lines = try String(contentsOf: dir.appendingPathComponent(file), encoding: .utf8)
                .components(separatedBy: "\n")
            var inActor = false
            for (index, line) in lines.enumerated() {
                if let first = line.first, !first.isWhitespace, first != "}", first != "/" {
                    inActor = line.hasPrefix("actor AccessibilityChannel")
                        || line.hasPrefix("extension AccessibilityChannel ") || line == "extension AccessibilityChannel {"
                }
                guard inActor, line.hasPrefix("    "), !line.hasPrefix("     ") else { continue }
                let words = line.trimmingCharacters(in: .whitespaces).split(separator: " ").map(String.init)
                guard let funcAt = words.firstIndex(of: "func") else { continue }
                let modifiers = words[..<funcAt]
                if modifiers.contains(where: { $0.hasPrefix("private") || $0.hasPrefix("fileprivate")
                    || $0 == "static" || $0 == "class" }) { continue }
                let name = String(words[funcAt + 1].prefix { $0.isLetter || $0.isNumber || $0 == "_" })
                entries.append(name)
                if exempt.contains(name) { continue }
                let body = lines[index...].prefix { $0 != "    }" }.joined(separator: "\n")
                if !modifiers.contains("nonisolated") || !body.contains("admitted") {
                    violations.append("\(file):\(index + 1) \(name)")
                }
            }
        }
        for name in ["execute", "readFreshSessionPopulation", "readTrackStates", "readMixerStates"] {
            #expect(entries.contains(name), "entry point \(name) was not enumerated")
        }
        #expect(violations.isEmpty, "entry points bypassing admitted: \(violations)")
    }
}
