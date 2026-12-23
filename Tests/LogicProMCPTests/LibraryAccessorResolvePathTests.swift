import Foundation
import Testing
@testable import LogicProMCP

@Suite("T3: resolvePath")
struct LibraryAccessorResolvePathTests {

    // -- parsePath tests --

    @Test func testParsePath_SimpleTwoSegment() async throws {
        let parts = LibraryAccessor.parsePath("Bass/Sub Bass")
        #expect(parts == ["Bass", "Sub Bass"])
    }

    @Test func testParsePath_EscapedSlash() async throws {
        // "Bass\/Sub" → literal single segment "Bass/Sub"
        let parts = LibraryAccessor.parsePath(#"Bass\/Sub"#)
        #expect(parts == ["Bass/Sub"])
    }

    @Test func testParsePath_TrailingSlashStripped() async throws {
        let parts = LibraryAccessor.parsePath("Bass/")
        #expect(parts == ["Bass"])
    }

    @Test func testParsePath_EmptyPath_Nil() async throws {
        #expect(LibraryAccessor.parsePath("") == nil)
        #expect(LibraryAccessor.parsePath("   ") == nil)
    }

    @Test func testParsePath_EmptySegment_Nil() async throws {
        #expect(LibraryAccessor.parsePath("A//C") == nil)
    }

    @Test func testParsePath_DisambiguatedIndex_Kept() async throws {
        let parts = LibraryAccessor.parsePath("Synth/Pad[1]")
        #expect(parts == ["Synth", "Pad[1]"])
    }

    // -- resolvePath from cached LibraryRoot --

    private func sampleRoot() -> LibraryRoot {
        // Root → Bass [Sub, Funky], Orch → Strings [Warm, Bright] (depth-3), Synth → Pad[0], Pad[1]
        let warm = LibraryNode(name: "Warm", path: "Orch/Strings/Warm", kind: .leaf, children: [])
        let bright = LibraryNode(name: "Bright", path: "Orch/Strings/Bright", kind: .leaf, children: [])
        let strings = LibraryNode(name: "Strings", path: "Orch/Strings", kind: .folder, children: [warm, bright])
        let orch = LibraryNode(name: "Orch", path: "Orch", kind: .folder, children: [strings])

        let sub = LibraryNode(name: "Sub", path: "Bass/Sub", kind: .leaf, children: [])
        let funky = LibraryNode(name: "Funky", path: "Bass/Funky", kind: .leaf, children: [])
        let bass = LibraryNode(name: "Bass", path: "Bass", kind: .folder, children: [sub, funky])

        let p0 = LibraryNode(name: "Pad", path: "Synth/Pad[0]", kind: .leaf, children: [])
        let p1 = LibraryNode(name: "Pad", path: "Synth/Pad[1]", kind: .leaf, children: [])
        let synth = LibraryNode(name: "Synth", path: "Synth", kind: .folder, children: [p0, p1])

        // Literal-slash preset for escape test
        let weird = LibraryNode(name: "Sub/Thing", path: #"Foo/Sub\/Thing"#, kind: .leaf, children: [])
        let foo = LibraryNode(name: "Foo", path: "Foo", kind: .folder, children: [weird])

        let r = LibraryNode(name: "(library-root)", path: "", kind: .folder, children: [bass, orch, synth, foo])
        return LibraryRoot(
            generatedAt: "2026-04-12T00:00:00Z",
            scanDurationMs: 0, measuredSettleDelayMs: 0,
            selectionRestored: false,
            truncatedBranches: 0, probeTimeouts: 0, cycleCount: 0,
            nodeCount: 12, leafCount: 6, folderCount: 5,
            root: r,
            categories: ["Bass", "Orch", "Synth", "Foo"],
            presetsByCategory: [:]
        )
    }

    @Test func testResolvePath_Depth1Leaf() async throws {
        let r = LibraryAccessor.resolvePath("Bass/Sub", in: sampleRoot())
        let isHit = r.exists
        let hasNoMiss = r.miss == nil
        #expect(isHit)
        #expect(r.kind == .leaf)
        #expect(r.matchedPath == "Bass/Sub")
        #expect(hasNoMiss)
    }

    @Test func testResolvePath_Depth3Leaf() async throws {
        let r = LibraryAccessor.resolvePath("Orch/Strings/Warm", in: sampleRoot())
        #expect(r.kind == .leaf)
        #expect(r.matchedPath == "Orch/Strings/Warm")
    }

    @Test func testResolvePath_MissingLeaf_CarriesSegmentNotFoundMiss() async throws {
        let r = LibraryAccessor.resolvePath("Bass/Nope", in: sampleRoot())
        let isMiss = !r.exists
        let expectedMiss: LibraryAccessor.PathResolution.Miss = .segmentNotFound(
            segment: "Nope", under: "Bass"
        )
        #expect(isMiss)
        #expect(r.kind == nil)
        #expect(r.miss == expectedMiss)
    }

    @Test func testResolvePath_EscapedSlash() async throws {
        let r = LibraryAccessor.resolvePath(#"Foo/Sub\/Thing"#, in: sampleRoot())
        let isHit = r.exists
        #expect(isHit)
        #expect(r.kind == .leaf)
    }

    @Test func testResolvePath_DisambiguatedDuplicate() async throws {
        let r = LibraryAccessor.resolvePath("Synth/Pad[1]", in: sampleRoot())
        let isHit = r.exists
        #expect(isHit)
        #expect(r.kind == .leaf)
        #expect(r.matchedPath == "Synth/Pad[1]")
    }

    @Test func testResolvePath_FolderPath_KindFolder() async throws {
        let r = LibraryAccessor.resolvePath("Orch", in: sampleRoot())
        let isHit = r.exists
        #expect(isHit)
        #expect(r.kind == .folder)
        #expect((r.children ?? []).contains("Strings"))
    }

    @Test func testResolvePath_EmptyPath_CarriesMalformedPathMiss() async throws {
        let r = LibraryAccessor.resolvePath("", in: sampleRoot())
        let isMiss = !r.exists
        #expect(isMiss)
        #expect(r.miss == .malformedPath)
    }

    @Test func testResolvePath_EmptySegment_CarriesMalformedPathMiss() async throws {
        let r = LibraryAccessor.resolvePath("A//C", in: sampleRoot())
        let isMiss = !r.exists
        #expect(isMiss)
        #expect(r.miss == .malformedPath)
    }

    @Test func testResolvePath_TrailingSlash() async throws {
        let r = LibraryAccessor.resolvePath("Bass/", in: sampleRoot())
        let isHit = r.exists
        #expect(isHit)
        #expect(r.kind == .folder)
    }

    // -- selectByPath click sequence tests --

}

// MARK: - Test helpers

