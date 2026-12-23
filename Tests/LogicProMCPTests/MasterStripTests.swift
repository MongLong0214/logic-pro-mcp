@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

@Suite("Logic's Master strip")
struct MasterStripTests {
    @Test func theMasterStripIsKnownByItsDimButtonNotByItsName() {
        let b = FakeAXRuntimeBuilder()
        var id = 92_000
        func make(_ role: String, _ text: String) -> AXUIElement {
            id += 1
            let element = b.element(id)
            b.setRole(element, role)
            b.setAttribute(element, kAXDescriptionAttribute as String, text)
            return element
        }
        /// A strip whose name field reads Master.
        func isMaster(sliders: [String], buttons: [String]) -> Bool {
            let strip = make(kAXLayoutItemRole as String, "Master"), name = make(kAXTextFieldRole as String, "name")
            b.setAttribute(name, kAXValueAttribute as String, "Master")
            b.setChildren(strip, [name] + sliders.map { make(kAXSliderRole as String, $0) }
                + buttons.map { make(kAXButtonRole as String, $0) })
            return AXLogicProElements.isMasterStrip(strip, runtime: b.makeAXRuntime())
        }
        for dim in ["dim", "ディム", "dimmen", "atenuar", "diminuição", "衰减", "變暗"] {
            #expect(isMaster(sliders: ["volume fader"], buttons: ["mute", dim]))
        }
        #expect(!isMaster(sliders: ["volume fader", "pan"], buttons: ["mute", "solo", "Stereo Out"]), "a track")
        #expect(!isMaster(sliders: ["volume fader", "pan"], buttons: ["mute", "solo", "dim"]), "a track whose output is labelled dim")
        #expect(!isMaster(sliders: ["volume fader"], buttons: ["mute", "solo"]), "a VCA")
    }
}
