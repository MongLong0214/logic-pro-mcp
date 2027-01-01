@preconcurrency import ApplicationServices
import os
import Testing
@testable import LogicProMCP

/// LB-259: beside a high Mixer the scroll area of the track headers has the height 0 and its parent names it no more.
@Suite("#2075 the track list beside a Mixer that leaves no room", .serialized)
struct UndrawnTrackListTests {
    private let b = FakeAXRuntimeBuilder()
    private var window: AXUIElement { b.element(207_500) }
    private var split: AXUIElement { b.element(207_501) }
    private var scroll: AXUIElement { b.element(207_502) }
    private var rail: AXUIElement { b.element(207_503) }
    private var row: AXUIElement { b.element(207_504) }

    private func draw(height: CGFloat, listed: Bool) {
        let chain = [(window, kAXWindowRole, nil as AXUIElement?), (split, kAXSplitGroupRole, window), (scroll, kAXScrollAreaRole, split),
                     (rail, kAXGroupRole, scroll), (row, kAXLayoutItemRole, rail)]
        for (element, role, parent) in chain {
            b.setRole(element, role as String)
            if let parent { b.setAttribute(element, kAXParentAttribute as String, parent) }
        }
        b.setAttribute(rail, kAXDescriptionAttribute as String, AXLocalePolicy.trackHeadersDescription.canonical)
        var size = CGSize(width: 180, height: height)
        b.setAttribute(scroll, kAXSizeAttribute as String, AXValueCreate(.cgSize, &size)!)
        b.setChildren(window, [split])
        b.setChildren(split, listed ? [scroll] : [])
        b.setChildren(scroll, [rail])
        b.setChildren(rail, [row])
    }

    private func found(permitted: Bool) -> AXUIElement? {
        UndrawnTrackList.$isPermitted.withValue(permitted) {
            AXLogicProElements.trackHeadersLandmark(in: window, runtime: b.makeAXRuntime())
        }
    }

    @Test func theListFoundLastIsReadWhereItIsPermitted() throws {
        try UndrawnTrackList.$held.withValue(.init(initialState: nil)) {
            draw(height: 700, listed: true)
            let drawn = try #require(found(permitted: false))
            #expect(CFEqual(drawn, rail))
            draw(height: 0, listed: false)
            #expect(found(permitted: false) == nil)
            let undrawn = try #require(found(permitted: true))
            #expect(CFEqual(undrawn, rail))
        }
    }

    @Test func aListThatIsGoneForAnotherReasonIsNotRead() {
        UndrawnTrackList.$held.withValue(.init(initialState: nil)) {
            draw(height: 700, listed: true)
            _ = found(permitted: false)
            draw(height: 700, listed: false)
            #expect(found(permitted: true) == nil)
        }
    }

    @Test func aListOfAnotherWindowIsNotRead() {
        UndrawnTrackList.$held.withValue(.init(initialState: nil)) {
            draw(height: 700, listed: true)
            _ = found(permitted: false)
            draw(height: 0, listed: false)
            let other = b.element(207_510)
            b.setRole(other, kAXWindowRole as String)
            let read = UndrawnTrackList.$isPermitted.withValue(true) {
                AXLogicProElements.trackHeadersLandmark(in: other, runtime: b.makeAXRuntime())
            }
            #expect(read == nil)
        }
    }
}
