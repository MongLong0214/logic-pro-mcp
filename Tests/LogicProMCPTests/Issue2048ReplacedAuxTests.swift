@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

// #2048 finding 1 (Logic Pro Creator Studio 13.0.1, French): once a second Aux was made, Logic drew the first
// Aux with a new AX element, and no strip carries an AXIdentifier. remove_aux_bus_verified then refused the
// first Aux with `aux_identity` even after the second was gone, though its name, input, output and controls
// read as in the receipt. A new element is the receiver only when nothing else could be it.

private let noSends = [SendSlotObservation(ordinal: 0, state: .observedEmpty)]

private func route(_ name: String?, _ input: AXLogicProElements.InputSlotReading,
                   output: String = "Stereo Output") -> AuxBus.Strip {
    AuxBus.Strip(name: name, input: input, output: .destination(output), sends: noSends)
}

private struct Strips {
    let b = FakeAXRuntimeBuilder()
    let vox = route("Vox", .source("Input 1"))
    let aux = route("Aux 1", .source("Bus 1"))
    let out = route("Stereo Out", .noSlot)
    let old: AuxBus.Drawing

    init() {
        old = AuxBus.Drawing(elements: [b.element(2048_01), b.element(2048_02), b.element(2048_03)],
                             routes: [vox, aux, out])
    }

    /// The same three strips, the Aux under a new element unless `element` names another.
    func redrawn(_ routes: [AuxBus.Strip]? = nil, element: AXUIElement? = nil) -> AuxBus.Drawing {
        AuxBus.Drawing(elements: [old.elements[0], element ?? b.element(2048_12), old.elements[2]],
                       routes: routes ?? old.routes)
    }
}

@Test func aReplacedAuxWithItsOwnUniqueRouteIsStillTheReceiver() {
    let s = Strips()
    #expect(s.aux.complete)
    #expect(s.redrawn().retainsReceiver(s.old, at: 1))
}

@Test func theSameElementIsTheReceiverAsBefore() {
    let s = Strips()
    #expect(s.old.retainsReceiver(s.old, at: 1))
}

@Test(arguments: ["name", "input", "output"])
func aReplacedAuxThatReadsDifferentlyIsNotTheReceiver(field: String) {
    let s = Strips()
    let changed = switch field {
    case "name": route("Aux 2", .source("Bus 1"))
    case "input": route("Aux 1", .source("Bus 2"))
    default: route("Aux 1", .source("Bus 1"), output: "Bus 3")
    }
    #expect(!s.redrawn([s.vox, changed, s.out]).retainsReceiver(s.old, at: 1))
}

@Test(arguments: ["same name", "same name spaced", "same input", "same bus", "unread input", "unnamed"])
func aReplacedAuxThatAnotherStripCouldBeIsNotTheReceiver(twin: String) {
    let s = Strips()
    let other = switch twin {
    case "same name": route("Aux 1", .source("Bus 5"))
    case "same name spaced": route(" aux 1", .source("Bus 5"))
    case "same input": route("Aux 9", .source("Bus 1"))
    case "same bus": route("Aux 9", .source("버스 1"))
    case "unread input": route("Aux 9", .unreadable)
    default: route(nil, .source("Bus 5"))
    }
    let now = AuxBus.Drawing(elements: s.redrawn().elements + [s.b.element(2048_14)],
                             routes: [s.vox, s.aux, s.out, other])
    #expect(!now.retainsReceiver(s.old, at: 1))
    // A twin in the drawing of the receipt is as ambiguous as one in the drawing of now.
    let before = AuxBus.Drawing(elements: s.old.elements + [s.b.element(2048_04)], routes: [s.vox, s.aux, s.out, other])
    let after = AuxBus.Drawing(elements: s.redrawn().elements + [before.elements[3]], routes: before.routes)
    #expect(!after.retainsReceiver(before, at: 1))
}

@Test func anElementThatStoodElsewhereBeforeIsNotTheReceiver() {
    let s = Strips()
    // Vox's old element now says what the Aux said: a moved strip, not a redrawn one.
    #expect(!s.redrawn(element: s.old.elements[0]).retainsReceiver(s.old, at: 1))
}

@Test func anAuxWithoutABusInputIsNotAcceptedByItsRoute() {
    let s = Strips()
    let noBus = route("Aux 1", .noSlot)
    let before = AuxBus.Drawing(elements: s.old.elements, routes: [s.vox, noBus, s.out])
    #expect(!s.redrawn([s.vox, noBus, s.out]).retainsReceiver(before, at: 1))
}
