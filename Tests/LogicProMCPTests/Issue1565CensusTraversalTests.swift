@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// Synthetic AX graphs exercise traversal and refusal, not a claim about the reporter's tree.
/// Reuse the ordinary injected AX runtime; no Logic process or wall-clock threshold is involved.
@Suite("#1565 control-bar census visits physical elements once", .serialized)
struct Issue1565CensusTraversalTests {
    private final class Reads: @unchecked Sendable {
        var batches: [AXUIElement] = []
        var roles: [AXUIElement] = []
        var children: [AXUIElement] = []
        var mainWindows = 0

        func count(_ element: AXUIElement, in values: [AXUIElement]) -> Int {
            values.filter { CFEqual($0, element) }.count
        }
    }

    private func runtime(_ builder: FakeAXRuntimeBuilder, reads: Reads, failingBatches: Bool = false) -> AXHelpers.Runtime {
        let base = builder.makeAXRuntime(
            attributeValueResultHandler: { element, attribute in
                if attribute == kAXRoleAttribute as String { reads.roles.append(element) }
                return nil
            },
            childrenResultHandler: { element in reads.children.append(element); return nil },
            setAttributeHandler: { _, _, _ in Issue.record("a census cannot write"); return false },
            performActionHandler: { _, _ in Issue.record("a census cannot act"); return false })
        return AXHelpers.Runtime(
            axApp: base.axApp, attributeValue: base.attributeValue,
            setAttributeValue: base.setAttributeValue, children: base.children,
            performAction: base.performAction, childCount: base.childCount,
            childrenResult: base.childrenResult, attributeValueResult: base.attributeValueResult,
            attributeValuesResult: { element, attributes in
                reads.batches.append(element)
                if failingBatches { return .failure(.init(raw: AXError.cannotComplete.rawValue)) }
                return .success(attributes.map { attribute in
                    if attribute == kAXChildrenAttribute as String { return base.children(element) as NSArray }
                    return base.attributeValue(element, attribute) ?? NSNull()
                })
            })
    }

    private func census(
        _ root: AXUIElement, batched: Bool, depth: Int = 32, runtime: AXHelpers.Runtime,
        permittingRead: () -> Bool = { true }
    ) -> Result<AXHelpers.Census, AXHelpers.AXStatusError> {
        if batched {
            return AXHelpers.censusDescendantResult(
                of: root, role: kAXGroupRole as String, maxDepth: depth, runtime: runtime,
                requiresCompleteTraversal: true, batchingRoleAndChildren: true,
                deduplicatingElements: true, permittingRead: permittingRead)
        }
        return AXLogicProElements.completeControlBarCensus(
            of: root, matching: [kAXGroupRole as String], terminalRoles: [kAXButtonRole as String],
            maxDepth: depth, runtime: runtime, permittingRead: permittingRead)
    }

    @Test("a shared subtree is acquired once instead of once per path", arguments: [true, false])
    func sharedSubtreeDoesNotAmplifyReads(batched: Bool) throws {
        let builder = FakeAXRuntimeBuilder(), reads = Reads()
        let root = builder.element(156_100)
        // Two different parents at each level expose the same next level. The graph has
        // 24 descendants, while traversing every path expands it to 8,190 visits.
        let levels = (0..<12).map { index in
            [builder.element(156_110 + index * 2), builder.element(156_111 + index * 2)]
        }
        let elements = levels.flatMap { $0 }
        builder.setChildren(root, levels[0])
        for index in levels.indices {
            for element in levels[index] {
                builder.setRole(element, kAXGroupRole as String)
                builder.setChildren(element, index + 1 < levels.count ? levels[index + 1] : [])
            }
        }

        let observed = try census(root, batched: batched, runtime: runtime(builder, reads: reads)).get()
        #expect(observed.candidates == elements.count)
        #expect(observed.matches.count == elements.count)
        for element in elements {
            #expect(observed.matches.filter { CFEqual($0, element) }.count == 1)
            #expect(reads.count(element, in: batched ? reads.batches : reads.roles) == 1)
            if !batched { #expect(reads.count(element, in: reads.children) == 1) }
        }
        #expect(reads.count(root, in: reads.children) == 1)
    }

    @Test("equal AX handles are one element even when their Swift objects differ", arguments: [true, false])
    func equalHandlesDoNotBecomeTwoCandidates(batched: Bool) throws {
        let builder = FakeAXRuntimeBuilder(), reads = Reads()
        let root = builder.element(156_130), first = builder.element(156_131)
        // FakeAXRuntimeBuilder constructs an application element with id + 1000. A second
        // handle for the same pid is CFEqual, but the fixture intentionally has no data for it.
        let alias = AXUIElementCreateApplication(157_131)
        #expect(CFEqual(first, alias))
        #expect(Unmanaged.passUnretained(first).toOpaque() != Unmanaged.passUnretained(alias).toOpaque())
        builder.setRole(first, kAXGroupRole as String)
        builder.setChildren(first, [])
        builder.setChildren(root, [first, alias])

        let observed = try census(root, batched: batched, runtime: runtime(builder, reads: reads)).get()
        #expect(observed.candidates == 1)
        #expect(CFEqual(try #require(observed.element), first))
        #expect(reads.count(first, in: batched ? reads.batches : reads.roles) == 1)
    }

    @Test("a back edge at the depth bound adds no unvisited node", arguments: [true, false])
    func rootBackEdgeDoesNotRevisitOrCountRoot(batched: Bool) throws {
        let builder = FakeAXRuntimeBuilder(), reads = Reads()
        let root = builder.element(156_140), child = builder.element(156_141)
        builder.setRole(root, kAXGroupRole as String)
        builder.setRole(child, kAXGroupRole as String)
        builder.setChildren(root, [child])
        builder.setChildren(child, [root])

        let observed = try census(root, batched: batched, depth: 1,
                                  runtime: runtime(builder, reads: reads)).get()
        #expect(observed.candidates == 1)
        #expect(CFEqual(try #require(observed.element), child))
        #expect(reads.count(root, in: reads.children) == 1)
        #expect(reads.count(root, in: reads.roles) == 0)
        #expect(reads.count(root, in: reads.batches) == 0)
    }

    @Test("an unseen node past the depth bound still refuses completeness", arguments: [true, false])
    func unseenDepthTailIsNotHiddenByDeduplication(batched: Bool) {
        let builder = FakeAXRuntimeBuilder(), reads = Reads()
        let root = builder.element(156_150), child = builder.element(156_151)
        let unseen = builder.element(156_152)
        builder.setRole(child, kAXGroupRole as String)
        builder.setRole(unseen, kAXGroupRole as String)
        builder.setChildren(root, [child])
        builder.setChildren(child, [root, unseen])
        builder.setChildren(unseen, [])

        let result = census(root, batched: batched, depth: 1, runtime: runtime(builder, reads: reads))
        guard case .failure(let error) = result else { Issue.record("unvisited is not absent"); return }
        #expect(error.raw == AXError.cannotComplete.rawValue)
        #expect(reads.count(unseen, in: reads.batches) == 0)
        #expect(reads.count(unseen, in: reads.roles) == 0)
    }

    @Test("nonbatched generic census deduplication remains opt in")
    func genericScalarOptInPreservesDefaultBehavior() throws {
        let builder = FakeAXRuntimeBuilder()
        let root = builder.element(156_160), child = builder.element(156_161)
        builder.setRole(child, kAXGroupRole as String)
        builder.setChildren(root, [child, child])
        builder.setChildren(child, [])
        let runtime = builder.makeAXRuntime()
        let ordinary = try AXHelpers.censusDescendantResult(
            of: root, role: kAXGroupRole as String, runtime: runtime,
            requiresCompleteTraversal: true).get()
        let deduplicated = try AXHelpers.censusDescendantResult(
            of: root, role: kAXGroupRole as String, runtime: runtime,
            requiresCompleteTraversal: true, deduplicatingElements: true).get()
        #expect(ordinary.candidates == 2)
        #expect(deduplicated.candidates == 1)
        #expect(CFEqual(try #require(deduplicated.element), child))
    }

    @Test("a depth-limited reader still expands a later shallower path", arguments: [true, false])
    func boundedReadersKeepTheirExistingDepthSemantics(batched: Bool) throws {
        let builder = FakeAXRuntimeBuilder(), reads = Reads()
        let root = builder.element(156_210), deep = builder.element(156_211)
        let shared = builder.element(156_212), target = builder.element(156_213)
        builder.setRole(deep, kAXGroupRole as String); builder.setRole(shared, kAXGroupRole as String)
        builder.setRole(target, kAXButtonRole as String)
        builder.setChildren(root, [deep, shared]); builder.setChildren(deep, [shared])
        builder.setChildren(shared, [target]); builder.setChildren(target, [])
        // Only complete censuses may deduplicate. At the first path's depth bound, shared's
        // children have not been read; the later shorter path must still discover target.
        let observed = try AXHelpers.censusDescendantResult(
            of: root, role: kAXButtonRole as String, maxDepth: 2, runtime: runtime(builder, reads: reads),
            batchingRoleAndChildren: batched, deduplicatingElements: true).get()
        #expect(observed.candidates == 1)
        #expect(CFEqual(try #require(observed.element), target))
    }

    @Test("a cutoff before traversal issues no native read", arguments: [true, false])
    func cancelledCensusDoesNotStart(batched: Bool) {
        let builder = FakeAXRuntimeBuilder(), reads = Reads()
        let result = census(builder.element(156_170), batched: batched,
                            runtime: runtime(builder, reads: reads), permittingRead: { false })
        guard case .failure = result else { Issue.record("a cancelled census cannot be complete"); return }
        #expect(reads.batches.isEmpty && reads.roles.isEmpty && reads.children.isEmpty)
    }

    private func makeBar(_ builder: FakeAXRuntimeBuilder, id: Int, role: String) -> AXUIElement {
        let bar = builder.element(id), play = builder.element(id + 1)
        builder.setRole(bar, role)
        builder.setAttribute(bar, kAXDescriptionAttribute as String, "Control Bar")
        builder.setRole(play, kAXCheckBoxRole as String)
        builder.setAttribute(play, kAXDescriptionAttribute as String, "Play")
        builder.setChildren(play, [])
        builder.setChildren(bar, [play])
        return bar
    }

    @Test("repeated control-bar handles do not manufacture ambiguity", arguments: [kAXGroupRole as String, kAXToolbarRole as String], [true, false])
    func repeatedBarHasOneCandidate(role: String, failingBatch: Bool) throws {
        let builder = FakeAXRuntimeBuilder(), reads = Reads()
        let root = builder.element(156_180)
        let bar = makeBar(builder, id: 156_181, role: role)
        builder.setChildren(root, [bar, bar])
        let found = try #require(AXLogicProElements.getControlBar(
            in: root, runtime: runtime(builder, reads: reads, failingBatches: failingBatch)))
        #expect(CFEqual(found, bar))
    }

    @Test("two different bars remain ambiguous even with matching labels and shared controls")
    func distinctBarsAreNotDeduplicatedByLabel() {
        let builder = FakeAXRuntimeBuilder(), reads = Reads()
        let root = builder.element(156_190)
        let first = makeBar(builder, id: 156_191, role: kAXGroupRole as String)
        let second = makeBar(builder, id: 156_193, role: kAXGroupRole as String)
        builder.setChildren(second, builder.makeAXRuntime().children(first))
        builder.setChildren(root, [first, second])
        #expect(AXLogicProElements.getControlBar(in: root, runtime: runtime(builder, reads: reads)) == nil)
    }

    @Test("an unreadable distinct container is not skipped beside a discovered bar")
    func unreadableContainerStillRefuses() {
        let builder = FakeAXRuntimeBuilder()
        let root = builder.element(156_200)
        let bar = makeBar(builder, id: 156_201, role: kAXGroupRole as String)
        let unknown = builder.element(156_203)
        builder.setRole(unknown, kAXGroupRole as String)
        builder.setChildren(root, [bar, bar, unknown])
        let base = builder.makeAXRuntime(
            childrenResultHandler: { element in
                CFEqual(element, unknown) ? .failure(.init(raw: AXError.cannotComplete.rawValue)) : nil
            }, setAttributeHandler: nil, performActionHandler: nil)
        let runtime = AXHelpers.Runtime(
            axApp: base.axApp, attributeValue: base.attributeValue,
            setAttributeValue: base.setAttributeValue, children: base.children,
            performAction: base.performAction, childCount: base.childCount,
            childrenResult: base.childrenResult, attributeValueResult: base.attributeValueResult,
            attributeValuesResult: { _, _ in .failure(.init(raw: AXError.cannotComplete.rawValue)) })
        #expect(AXLogicProElements.getControlBar(in: root, runtime: runtime) == nil)
    }

    @Test("candidate deduplication does not remove the direct-child role recheck")
    func directCandidateRoleFailureStillRefuses() {
        let builder = FakeAXRuntimeBuilder()
        let root = builder.element(156_215)
        let bar = makeBar(builder, id: 156_216, role: kAXGroupRole as String)
        builder.setChildren(root, [bar])
        let base = builder.makeAXRuntime()
        // The census itself now reads each role alone before its children (#1677 review), so
        // only the later role-only read of this element, the direct-child recheck, fails.
        let roleOnlyReads = Reads()
        let runtime = AXHelpers.Runtime(
            axApp: base.axApp, attributeValue: base.attributeValue,
            setAttributeValue: base.setAttributeValue, children: base.children,
            performAction: base.performAction, childCount: base.childCount,
            childrenResult: base.childrenResult, attributeValueResult: base.attributeValueResult,
            attributeValuesResult: { element, attributes in
                if CFEqual(element, bar), attributes == [kAXRoleAttribute as String] {
                    roleOnlyReads.batches.append(element)
                    if roleOnlyReads.batches.count > 1 {
                        return .failure(.init(raw: AXError.invalidUIElement.rawValue))
                    }
                }
                return .success(attributes.map { attribute in
                    if attribute == kAXChildrenAttribute as String { return base.children(element) as NSArray }
                    return base.attributeValue(element, attribute) ?? NSNull()
                })
            })
        #expect(AXLogicProElements.getControlBar(in: root, runtime: runtime) == nil)
        #expect(roleOnlyReads.batches.count == 2)
    }

    @Test("a tempo slider in the first root does not resolve fallback windows")
    func tempoRootResolutionIsLazy() throws {
        let builder = FakeAXRuntimeBuilder(), reads = Reads()
        let app = builder.element(156_220), window = builder.element(156_221)
        let bar = makeBar(builder, id: 156_222, role: kAXGroupRole as String)
        let slider = builder.element(156_224)
        builder.setAttribute(app, kAXMainWindowAttribute as String, window)
        builder.setRole(window, kAXWindowRole as String)
        builder.setRole(slider, kAXSliderRole as String)
        builder.setAttribute(slider, kAXDescriptionAttribute as String, "Tempo")
        builder.setChildren(slider, [])
        builder.setChildren(bar, builder.makeAXRuntime().children(bar) + [slider])
        builder.setChildren(window, [bar])
        let runtime = builder.makeLogicRuntime(appElement: app,
            attributeValueHandler: { _, attribute in
                if attribute == kAXMainWindowAttribute as String { reads.mainWindows += 1 }
                return nil
            }, setAttributeHandler: nil, performActionHandler: nil)
        #expect(CFEqual(try #require(AXLogicProElements.findTempoSlider(runtime: runtime)), slider))
        #expect(reads.mainWindows == 1)
    }

    @Test("756 permission checks can describe 151 descendant reads, not 756 nodes")
    func synthetic756WitnessIsAnAttributeFailure() throws {
        let builder = FakeAXRuntimeBuilder(), reads = Reads()
        let root = builder.element(156_230)
        let nodes = (0..<151).map { builder.element(156_240 + $0) }
        for node in nodes {
            builder.setRole(node, kAXStaticTextRole as String); builder.setChildren(node, [])
        }
        builder.setChildren(root, nodes)
        let failingNode = try #require(nodes.last)
        var nativeStatus = AXError.failure
        let nativeError = try #require(AXValueCreate(.axError, &nativeStatus))
        let base = builder.makeAXRuntime()
        let runtime = AXHelpers.Runtime(
            axApp: base.axApp, attributeValue: base.attributeValue,
            setAttributeValue: base.setAttributeValue, children: base.children,
            performAction: base.performAction, childCount: base.childCount,
            childrenResult: base.childrenResult, attributeValueResult: base.attributeValueResult,
            attributeValuesResult: { node, _ in
                reads.batches.append(node)
                let children: AnyObject = CFEqual(node, failingNode) ? nativeError : [] as NSArray
                return .success([kAXStaticTextRole as NSString, children])
            })
        var steps = 0
        let result = AXHelpers.censusDescendantResult(
            of: root, role: kAXGroupRole as String, maxDepth: 32, runtime: runtime,
            requiresCompleteTraversal: true, batchingRoleAndChildren: true,
            permittingRead: { steps += 1; return true })
        guard case .failure(let error) = result else { Issue.record("the embedded error is not absence"); return }
        #expect(error.raw == AXError.failure.rawValue)
        #expect(reads.batches.count == 151)
        #expect(steps == 2 + 150 * 5 + 4)
        #expect(steps == 756)
    }
}
