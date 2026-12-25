@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

// #1618. Frames are the ones read off Logic Pro 13.0 (ko), track "오디오 1", after Channel EQ,
// DeEsser 2 and Compressor were inserted: three occupied rows at y 502, 523, 544 (h 20) and one
// Audio Plug-in button at y 564, h 11, directly below them. Nothing here is read from a running Logic.

private func frame(_ b: FakeAXRuntimeBuilder, _ el: AXUIElement, y: CGFloat, height: CGFloat) {
    b.setAttribute(el, kAXPositionAttribute as String, axPoint(738, y))
    b.setAttribute(el, kAXSizeAttribute as String, axSize(70, height))
}

private func fullStrip(_ b: FakeAXRuntimeBuilder, occupiedCount: Int, stubHeight: CGFloat = 11) -> [AXUIElement] {
    var children: [AXUIElement] = []
    let names = ["Channel EQ", "DeEsser 2", "Compressor"]
    for i in 0..<occupiedCount {
        let sep = b.element(7000 + i)
        b.setAttribute(sep, kAXRoleAttribute as String, kAXButtonRole as String)
        b.setAttribute(sep, kAXDescriptionAttribute as String, "마디 삽입")
        frame(b, sep, y: 501 + CGFloat(i) * 21, height: 1)
        let g = b.element(7100 + i * 10)
        b.setAttribute(g, kAXRoleAttribute as String, kAXGroupRole as String)
        b.setAttribute(g, kAXDescriptionAttribute as String, names[i])
        frame(b, g, y: 502 + CGFloat(i) * 21, height: 20)
        let byp = b.element(7100 + i * 10 + 1), open = b.element(7100 + i * 10 + 2), list = b.element(7100 + i * 10 + 3)
        b.setChildren(g, [byp, open, list])
        b.setAttribute(byp, kAXRoleAttribute as String, kAXCheckBoxRole as String)
        b.setAttribute(byp, kAXDescriptionAttribute as String, "우회")
        b.setAttribute(byp, kAXValueAttribute as String, 0)
        b.setAttribute(open, kAXRoleAttribute as String, kAXButtonRole as String)
        b.setAttribute(open, kAXDescriptionAttribute as String, "열기")
        b.setAttribute(list, kAXRoleAttribute as String, kAXButtonRole as String)
        b.setAttribute(list, kAXDescriptionAttribute as String, "목록")
        children += [sep, g]
    }
    let stub = b.element(7900)
    b.setAttribute(stub, kAXRoleAttribute as String, kAXButtonRole as String)
    b.setAttribute(stub, kAXDescriptionAttribute as String, "오디오 플러그인")
    // The measured Korean strip publishes Quick Help on its Audio FX button.
    b.setAttribute(stub, kAXHelpAttribute as String, "오디오 이펙트 슬롯. 오디오 이펙트를 삽입합니다.")
    frame(b, stub, y: 501 + CGFloat(occupiedCount) * 21 + 1, height: stubHeight)
    return children + [stub]
}

@Test func trailingStubIsTheNextSlotWhenEveryFullRowIsTaken() throws {
    let b = FakeAXRuntimeBuilder()
    let children = fullStrip(b, occupiedCount: 3)
    let rt = b.makeAXRuntime()
    let read = AXLogicProElements.audioPluginInsertSlots(children: children, runtime: rt)
    #expect(read.count == 3)  // the inventory does not list the stub
    let stub = try #require(AXLogicProElements.trailingAppendStub(after: read, children: children, runtime: rt))
    #expect(stub.index == 3)
    #expect(stub.isEmpty)
}

@Test func trailingStubIsNotUsedWhenAFullEmptyRowExists() {
    let b = FakeAXRuntimeBuilder()
    var children = fullStrip(b, occupiedCount: 3)
    let empty = b.element(7950)
    b.setAttribute(empty, kAXRoleAttribute as String, kAXButtonRole as String)
    b.setAttribute(empty, kAXDescriptionAttribute as String, "오디오 플러그인")
    frame(b, empty, y: 565, height: 22)
    children.append(empty)
    let rt = b.makeAXRuntime()
    let read = AXLogicProElements.audioPluginInsertSlots(children: children, runtime: rt)
    #expect(AXLogicProElements.trailingAppendStub(after: read, children: children, runtime: rt) == nil)
}

@Test func slotShownAsPitchCorLinksToPitchCorrection() throws {
    // Measured: the insert slot and its AX description read `PitchCor`, not `Pitch Correction`.
    let spec = try #require(AccessibilityChannel.pluginInsertSpec(named: "Pitch Correction"))
    #expect(spec.matches("PitchCor"))
    #expect(spec.matches("Pitch Correction"))
    let compressor = try #require(AccessibilityChannel.pluginInsertSpec(named: "Compressor"))
    #expect(!compressor.matches("PitchCor"))
}
