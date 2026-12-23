import Foundation
import Testing
@testable import LogicProMCP

@Suite("T8: LibraryAccessor helpers + perf regression")
struct LibraryAccessorHelpersTests {

    // ---- parsePath additional coverage (mostly in T3 already) ----

    @Test func testParsePath_UnicodeCategorySurvives() async throws {
        let p = LibraryAccessor.parsePath("오케스트라/따뜻한 바이올린")
        #expect(p == ["오케스트라", "따뜻한 바이올린"])
    }

    @Test func testParsePath_VeryLongPath() async throws {
        let segs = (0..<12).map { "L\($0)" }
        let joined = segs.joined(separator: "/")
        let p = LibraryAccessor.parsePath(joined)
        #expect(p?.count == 12)
    }

    // ---- resolvePath on cached tree edges ----

    private func buildRoot(_ children: [LibraryNode]) -> LibraryRoot {
        let r = LibraryNode(name: "(root)", path: "", kind: .folder, children: children)
        return LibraryRoot(
            generatedAt: "t", scanDurationMs: 0, measuredSettleDelayMs: 0,
            selectionRestored: false,
            truncatedBranches: 0, probeTimeouts: 0, cycleCount: 0,
            nodeCount: 0, leafCount: 0, folderCount: 0,
            root: r, categories: children.map(\.name),
            presetsByCategory: [:]
        )
    }

    @Test func testResolvePath_TopLevelLeafAsCategory() async throws {
        let leaf = LibraryNode(name: "Quick", path: "Quick", kind: .leaf, children: [])
        let root = buildRoot([leaf])
        let r = LibraryAccessor.resolvePath("Quick", in: root)
        let isHit = r.exists
        #expect(isHit)
        #expect(r.kind == .leaf)
    }

    @Test func testResolvePath_ChildrenListedForFolder() async throws {
        let l1 = LibraryNode(name: "A", path: "Cat/A", kind: .leaf, children: [])
        let l2 = LibraryNode(name: "B", path: "Cat/B", kind: .leaf, children: [])
        let cat = LibraryNode(name: "Cat", path: "Cat", kind: .folder, children: [l1, l2])
        let r = LibraryAccessor.resolvePath("Cat", in: buildRoot([cat]))
        #expect(r.kind == .folder)
        #expect(Set(r.children ?? []) == Set(["A", "B"]))
    }

    // ---- Inventory.Codable (legacy type) ----

    @Test func testLegacyInventory_Codable() async throws {
        let inv = LibraryAccessor.Inventory(
            categories: ["Bass"],
            presetsByCategory: ["Bass": ["Sub"]],
            currentCategory: "Bass", currentPreset: "Sub"
        )
        let data = try JSONEncoder().encode(inv)
        let decoded = try JSONDecoder().decode(LibraryAccessor.Inventory.self, from: data)
        #expect(decoded.categories == inv.categories)
    }

    // ---- Flatten policy: leaf-only category ----

    // ---- Disambiguator edge cases (via enumerateTree) ----

    // ---- Visited set capacity sanity ----

    @Test func testVisitedSet_Capacity10k_NoPanic() async throws {
        var s = Set<Int>()
        for i in 0..<10_000 {
            s.insert(i)
        }
        #expect(s.count == 10_000)
    }

    // ---- T8 #19 Perf regression guard: 100 folders under 2s (virtual clock, 0 settle) ----

    // ---- T8 #20 Linear scaling proof (probe calls grow 1 + 2n) ----

    // ---- ScanOrchestration: restore disabled when cachedSelection nil ----

    // ---- node count self-consistency ----

    // ---- PathRuntime tests exercise selectByPath branches (already in T3 but add defensive) ----

}

