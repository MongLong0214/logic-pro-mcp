@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// #1906 live 12-20: `set_bypass_verified` refused with one hint covering six different strip
/// checks ("the bound strip is not the live one, or its insert slots, sends and I/O did not all
/// read"), and refused the `trk_` reference logic://tracks issues as stale. The refusal now names the
/// check that failed with what it observed, and a `trk_`/`ins_` reference names the Mixer strip at
/// the same position when that strip carries the track's name, or says the orders differ.
@Suite(.serialized)
struct Issue1906BypassTargetTests {
    private func body(_ result: ChannelResult) -> [String: Any] {
        let text: String
        switch result { case .success(let value), .error(let value), .notSent(let value): text = value }
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]) ?? [:]
    }

    private func held(_ fx: Issue291InputAssignmentTests.Fixture) async throws -> AXMixerStripBinding.Binding {
        let reference = try await Issue1694InsertBypassTests.physicalMixerReference(fx)
        return try #require(await reference.registry.resolve(.init(rawValue: reference.reference))?.physicalMixerStrip)
    }

    @Test func retiredStripNamesTheLiveIndexCheck() async throws {
        let fx = try Issue291InputAssignmentTests.Fixture()
        let binding = try await held(fx)
        fx.f.reorder([1])
        var presses = 0
        let result = await AXMixerStripBinding.$current.withValue(binding) {
            await AccessibilityChannel.insertBypassVerified(params: ["slot": "0", "bypassed": "true"],
                runtime: fx.runtime, press: { _ in presses += 1; return true }, transportStopped: { true })
        }
        let object = body(result)
        let failure = try #require(object["read_failure"] as? [String: Any])
        #expect(object["error"] as? String == "readback_unavailable")
        #expect(failure["check"] as? String == "strip_not_live")
        #expect(failure["live_index_check"] as? String == "strip_not_in_mixer")
        #expect(failure["mixer_strip_count"] as? Int == 1)
        #expect((object["hint"] as? String ?? "").contains("strip_not_live"))
        #expect(presses == 0)
    }

    @Test func unreadableStripChildIsNamedWithItsPosition() async throws {
        let fx = try Issue291InputAssignmentTests.Fixture()
        let binding = try await held(fx)
        let hidden = fx.f.b.element(1_906_101)
        fx.f.b.setAttribute(hidden, kAXRoleAttribute as String, kAXGroupRole as String)
        fx.f.b.setChildren(binding.strip, [hidden] + fx.f.b.makeAXRuntime().children(binding.strip))
        fx.f.childrenReadResult = { CFEqual($0, hidden) ? .failure(.init(raw: AXError.cannotComplete.rawValue)) : nil }
        let read = AXMixerStripBinding.$current.withValue(binding) {
            AccessibilityChannel.readInsertBypassChecked(slot: 0, runtime: fx.f.logic)
        }
        guard case .failed(let failure) = read else { Issue.record("expected a named failure"); return }
        // The send census walks the strip's children first, so it is the check that names this.
        #expect(failure.check == "send_slots_unread")
    }

    @Test func emptyGroupOnTheStripIsNamedWithItsPosition() async throws {
        let fx = try Issue291InputAssignmentTests.Fixture()
        let binding = try await held(fx)
        let empty = fx.f.b.element(1_906_105)
        fx.f.b.setAttribute(empty, kAXRoleAttribute as String, kAXGroupRole as String)
        fx.f.b.setChildren(empty, [])
        fx.f.b.setChildren(binding.strip, [empty] + fx.f.b.makeAXRuntime().children(binding.strip))
        let read = AXMixerStripBinding.$current.withValue(binding) {
            AccessibilityChannel.readInsertBypassChecked(slot: 0, runtime: fx.f.logic)
        }
        guard case .failed(let failure) = read else { Issue.record("expected a named failure"); return }
        #expect(failure.check == "empty_group_on_strip")
        #expect(failure.observed["child_index"] as? Int == 0)
        #expect(failure.observed["role"] as? String == "s:" + (kAXGroupRole as String))
    }

    @Test func hiddenInsertRowIsNamedWithItsLabels() async throws {
        let fx = try Issue291InputAssignmentTests.Fixture()
        let binding = try await held(fx)
        let row = fx.f.b.element(1_906_110), open = fx.f.b.element(1_906_111)
        fx.f.b.setAttribute(row, kAXRoleAttribute as String, kAXGroupRole as String)
        fx.f.b.setAttribute(open, kAXRoleAttribute as String, kAXButtonRole as String)
        fx.f.b.setAttribute(open, kAXTitleAttribute as String, "open")
        fx.f.b.setChildren(row, [open])
        fx.f.b.setChildren(binding.strip, [row] + fx.f.b.makeAXRuntime().children(binding.strip))
        let read = AXMixerStripBinding.$current.withValue(binding) {
            AccessibilityChannel.readInsertBypassChecked(slot: 0, runtime: fx.f.logic)
        }
        guard case .failed(let failure) = read else { Issue.record("expected a named failure"); return }
        #expect(failure.check == "unresolved_insert_row")
        #expect(failure.observed["child_index"] as? Int == 0)
        #expect(failure.observed["insert_row_labels"] as? [String] == ["open"])
    }

    @Test func completeStripStillReads() async throws {
        let fx = try Issue291InputAssignmentTests.Fixture()
        let binding = try await held(fx)
        let read = AXMixerStripBinding.$current.withValue(binding) {
            AccessibilityChannel.readInsertBypassChecked(slot: 0, runtime: fx.f.logic)
        }
        #expect(read.reading != nil)
    }

    // MARK: - trk_ / ins_ references

    /// Strip names as the Mixer shows them, left to right; the Arrange headers are A, B.
    private func session(stripNames: [String]) async throws
        -> (fx: Issue291InputAssignmentTests.Fixture, cache: StateCache, registry: TargetRegistry,
            router: ChannelRouter, trackRefs: [Int: String]) {
        let fx = try Issue291InputAssignmentTests.Fixture()
        for (index, name) in stripNames.enumerated() {
            fx.f.b.setAttribute(fx.f.b.element(2_910_104 + index * 10), kAXValueAttribute as String, name)
        }
        let held = try await Issue1694InsertBypassTests.physicalMixerReference(fx)
        let router = ChannelRouter()
        await router.register(fx.f.channel(logicOverride: fx.runtime))
        let tracks = try await ResourceHandlers.read(uri: "logic://tracks", cache: held.cache, router: router,
            targetRegistry: held.registry, fileReader: .unavailable)
        let rows = try #require(sharedJSONObject(sharedResourceText(tracks))?["data"] as? [[String: Any]])
        var refs: [Int: String] = [:]
        for row in rows { if let id = row["id"] as? Int, let ref = row["track_ref"] as? String { refs[id] = ref } }
        return (fx, held.cache, held.registry, router, refs)
    }

    private func bypass(_ ref: String, slot: Int, _ s: (fx: Issue291InputAssignmentTests.Fixture, cache: StateCache,
                        registry: TargetRegistry, router: ChannelRouter, trackRefs: [Int: String])) async -> [String: Any] {
        let result = await FeatureFlags.withAdr002TargetRefForTests(true) {
            await PluginsDispatcher.handle(verifiedGate: VerifiedOpGate(), command: "set_bypass_verified",
                params: ["target_ref": .string(ref), "slot": .int(slot), "bypassed": .bool(true)],
                router: s.router, cache: s.cache, targetRegistry: s.registry, axRuntime: s.fx.runtime)
        }
        return sharedJSONObject(sharedToolText(result)) ?? [:]
    }

    @Test func trackRefWhoseMixerPositionHoldsAnotherStripNamesTheMixRef() async throws {
        // The fixture's Mixer shows B, A while the Arrange order is A, B.
        let s = try await session(stripNames: ["B", "A"])
        let ref = try #require(s.trackRefs[0])
        let object = await bypass(ref, slot: 0, s)
        #expect(object["error"] as? String == "stale_target_reference")
        #expect(object["mixer_strip_name"] as? String == "B")
        #expect(object["mixer_position"] as? Int == 0)
        #expect((object["hint"] as? String ?? "").contains("mixer_strip_ref"))
        let wrote = try #require(object["write_attempted"] as? Bool)
        #expect(!wrote)
        #expect(s.fx.f.mutations.isEmpty)
    }

    @Test func trackRefBindsTheStripAtItsPositionAndReachesTheStripRead() async throws {
        let s = try await session(stripNames: ["A", "B"])
        let ref = try #require(s.trackRefs[0])
        let object = await bypass(ref, slot: 0, s)
        // The fixture strip has no inserts: the refusal comes from the strip read, past every binding.
        #expect(object["error"] as? String == "element_not_found")
        #expect(object["operation"] as? String == "plugins.set_bypass_verified")
        #expect(s.fx.f.mutations.isEmpty)
    }

    @Test func insertRefWithAnotherSlotIsRefusedBeforeAnyRead() async throws {
        let s = try await session(stripNames: ["A", "B"])
        let descriptor = TargetDescriptor(trackIndex: 0, trackName: "A")
        let reference = try #require(await s.registry.bind(
            kind: .pluginInsert, descriptor: descriptor,
            fingerprint: TargetRefResolver.pluginInsertFingerprint(descriptor: descriptor, insert: 2,
                                                                   pluginIdentity: "logic.stock.effect.compressor"),
            snapshot: await s.registry.currentSnapshot))
        let object = await bypass(reference.rawValue, slot: 1, s)
        #expect(object["error"] as? String == "stale_target_reference")
        #expect((object["hint"] as? String ?? "").contains("slot 1 is not the slot of the insert reference (2)"))
        #expect(s.fx.f.mutations.isEmpty)
    }
}
