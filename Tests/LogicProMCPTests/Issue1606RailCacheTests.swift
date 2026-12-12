@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// #1606: a header write reuses the last rail only while the window, the rail rows and the header
/// names all match. Every mismatch walks the window again and answers from that walk.
@Suite("Issue1606 rail cache")
struct Issue1606RailCacheTests {
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func bump() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }

    struct Fixture {
        let b: FakeAXRuntimeBuilder
        let window: AXUIElement
        let list: AXUIElement
        let rows: [AXUIElement]
        let fields: [AXUIElement]
        let walks = Counter()
        let runtime: AXLogicProElements.Runtime

        init(base: Int) {
            let b = FakeAXRuntimeBuilder()
            self.b = b
            window = b.element(base)
            list = b.element(base + 1)
            let rows = (0..<3).map { b.element(base + 10 + $0) }
            let fields = (0..<3).map { b.element(base + 20 + $0) }
            self.rows = rows
            self.fields = fields
            b.setRole(window, kAXWindowRole as String)
            b.setChildren(window, [list])
            b.setRole(list, kAXListRole as String)
            b.setAttribute(list, kAXIdentifierAttribute as String, "Track Headers")
            b.setChildren(list, rows)
            for (i, row) in rows.enumerated() {
                b.setRole(row, kAXLayoutItemRole as String)
                b.setChildren(row, [fields[i]])
                b.setRole(fields[i], kAXTextFieldRole as String)
                b.setChildren(fields[i], [])
                b.setAttribute(fields[i], kAXDescriptionAttribute as String, "Track \(i)")
            }
            let window = window, walks = walks
            let ax = b.makeAXRuntime(childrenResultHandler: { element in
                if CFEqual(element, window) { walks.bump() }
                return nil
            }, setAttributeHandler: nil, performActionHandler: nil)
            runtime = .init(logicProPID: { 1 }, ax: ax)
        }

        func rowsRead(_ cache: AXTrackHeaderRailCache, in window: AXUIElement? = nil) -> [AXUIElement]? {
            if case .read(let headers) = cache.headers(in: window ?? self.window, runtime: runtime) { return headers }
            return nil
        }
    }

    private func same(_ a: [AXUIElement]?, _ b: [AXUIElement]) -> Bool {
        guard let a, a.count == b.count else { return false }
        return zip(a, b).allSatisfy { CFEqual($0, $1) }
    }

    @Test("an unchanged window, rail and names reuse the rail without a window walk")
    func hit() {
        let f = Fixture(base: 1_606_600), cache = AXTrackHeaderRailCache()
        #expect(same(f.rowsRead(cache), f.rows))
        #expect(cache.lastOutcome == .noEntry)
        let walked = f.walks.value
        #expect(walked > 0)
        #expect(same(f.rowsRead(cache), f.rows))
        #expect(cache.lastOutcome == .hit)
        #expect(f.walks.value == walked)
    }

    @Test("a different window falls back to the full walk")
    func windowChanged() {
        let f = Fixture(base: 1_606_700), other = Fixture(base: 1_606_750)
        let cache = AXTrackHeaderRailCache()
        _ = f.rowsRead(cache)
        // The second fixture's runtime answers both trees' reads only for its own elements, so read
        // it through its own runtime after priming on the first.
        if case .read(let headers) = cache.headers(in: other.window, runtime: other.runtime) {
            #expect(same(headers, other.rows))
        } else { Issue.record("expected the second window's rows") }
        #expect(cache.lastOutcome == .windowChanged)
        #expect(other.walks.value > 0)
    }

    @Test("a changed row set falls back to the full walk and answers the new rows")
    func rowsChanged() {
        let f = Fixture(base: 1_606_800), cache = AXTrackHeaderRailCache()
        _ = f.rowsRead(cache)
        let walked = f.walks.value
        let reordered = [f.rows[1], f.rows[0], f.rows[2]]
        f.b.setChildren(f.list, reordered)
        #expect(same(f.rowsRead(cache), reordered))
        #expect(cache.lastOutcome == .rowsChanged)
        #expect(f.walks.value > walked)
    }

    @Test("a renamed header falls back to the full walk")
    func namesChanged() {
        let f = Fixture(base: 1_606_900), cache = AXTrackHeaderRailCache()
        _ = f.rowsRead(cache)
        let walked = f.walks.value
        f.b.setAttribute(f.fields[2], kAXDescriptionAttribute as String, "Renamed")
        #expect(same(f.rowsRead(cache), f.rows))
        #expect(cache.lastOutcome == .namesChanged)
        #expect(f.walks.value > walked)
        // The new names are the new witness.
        _ = f.rowsRead(cache)
        #expect(cache.lastOutcome == .hit)
    }

    @Test("an unreadable header name is never cached")
    func unreadableNameNotCached() {
        let f = Fixture(base: 1_606_950), cache = AXTrackHeaderRailCache()
        f.b.setChildren(f.rows[1], [])
        _ = f.rowsRead(cache)
        _ = f.rowsRead(cache)
        #expect(cache.lastOutcome == .noEntry)
    }

    @Test("a window that turned into the project picker refuses a hit like the full walk does")
    func pickerRefused() {
        let f = Fixture(base: 1_606_980), cache = AXTrackHeaderRailCache()
        _ = f.rowsRead(cache)
        f.b.setAttribute(f.window, kAXTitleAttribute as String, "Choose a Project")
        guard case .unavailable = cache.headers(in: f.window, runtime: f.runtime) else {
            Issue.record("expected the picker to refuse the rail"); return
        }
        #expect(cache.lastOutcome == .picker)
    }
}
