@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

// Logic 13.0 (7801), 2026-12-25. Every direct child in the two Inspector
// strips and seven Mixer strips. Only role, description and Help title remain.
struct StripSlotsWithoutHelpTests {
    private typealias AX = AXLogicProElements
    private typealias Rows = [[String]]

    private func strips(_ locale: String) throws -> [Rows] {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/AX/logic-13-strip-\(locale).json")
        return try JSONDecoder().decode([Rows].self, from: Data(contentsOf: file))
    }

    private func read(_ rows: Rows, removingHelp: Bool = false, failed: Int? = nil) -> [AX.StripSlot]? {
        let builder = FakeAXRuntimeBuilder()
        let children = rows.enumerated().map { index, row in
            let child = builder.element(100 + index)
            builder.setAttribute(child, kAXRoleAttribute, row[0])
            builder.setAttribute(child, kAXDescriptionAttribute, row[1])
            if !removingHelp && row.count == 3 { builder.setAttribute(child, kAXHelpAttribute, row[2]) }
            if ["B256", "B255"].contains(row[1]) {
                let bypass = builder.element(501 + index * 2), list = builder.element(502 + index * 2)
                builder.setAttribute(bypass, kAXRoleAttribute, kAXCheckBoxRole)
                builder.setAttribute(list, kAXRoleAttribute, kAXButtonRole)
                builder.setChildren(child, [bypass, list])
            }
            return child
        }
        let runtime = builder.makeAXRuntime(attributeValueResultHandler: { element, key in
            guard let failed, key == kAXHelpAttribute, CFEqual(element, children[failed]) else { return nil }
            return .failure(.init(raw: AXError.cannotComplete.rawValue))
        }, setAttributeHandler: nil, performActionHandler: nil)
        guard let slots = AX.StripSlots(children, runtime: runtime) else { return nil }
        return children.compactMap { slots.kind($0, runtime: runtime) }
    }

    @Test func everyStripAgreesWithEnglishHelp() throws {
        let en = try strips("en-US"), it = try strips("it-IT")
        try #require(en.count == 9 && it.count == en.count)
        for index in en.indices {
            let expected = try #require(read(en[index]))
            #expect(expected.count == en[index].count)
            #expect(read(en[index], removingHelp: true) == expected)
            #expect(read(it[index]) == expected)
        }
    }

    @Test func assignedSendAndKnob() throws {
        // docs/observations/2026-09-27-an-assigned-send-is-a-group-named-by-its-destination-beside-its-knob.json
        var rows = try strips("en-US")[0]
        let i = try #require(rows.firstIndex { $0[1] == "send button" }) + 1
        rows.insert(contentsOf: [["AXGroup", "B256"], ["AXSlider", "send knob", "Send Level knob."]], at: i)
        let expected = try #require(read(rows))
        #expect(expected[i - 1] == .send && expected[i + 1] == .sendLevel)
        #expect(read(rows, removingHelp: true) == expected)
        rows.remove(at: i + 1)
        #expect(read(rows, removingHelp: true) == nil)
    }

    @Test func noGuessOnPartialHelpReadFailureOrMalformedOrder() throws {
        var rows = try strips("it-IT")[0]
        let i = try #require(rows.firstIndex { $0[0] == "AXPopUpButton" })
        #expect(read(rows, failed: i) == nil)
        rows[0].append("Name field.")
        #expect(!(try #require(read(rows))).contains(.output))
        rows[0].removeLast()
        rows.swapAt(i + 1, i + 2)
        #expect(read(rows) == nil)
        rows.swapAt(i + 1, i + 2)
        rows.insert(rows[i], at: i)
        #expect(read(rows) == nil)
    }

    @Test func hiddenComponentsNeverPromoteNeighbours() throws {
        let audio = try strips("en-US")[0]
        let start = try #require(audio.firstIndex { $0[0] == "AXPopUpButton" })
        for i in start...(start + 6) {
            var hidden = audio
            hidden.remove(at: i)
            #expect(read(hidden, removingHelp: true) == nil)
        }
        var hidden = audio
        hidden.removeSubrange((start + 1)...(start + 2))
        #expect(read(hidden, removingHelp: true) == nil)
        var aux = audio
        aux[start + 5][1] = "Bus 55"
        #expect(read(aux, removingHelp: true)?[start + 5] == .input)
        // Stack names confer no authority. A folder without these anchors refuses.
        var stack = audio
        stack.insert(["AXButton", "Track Stack"], at: 1)
        #expect(read(stack, removingHelp: true) == read(stack))
        stack.removeAll { $0[1] == "channel mode" }
        #expect(read(stack, removingHelp: true) == nil)
    }

    @Test func nonRoutingShapesAndLoadedMIDI() throws {
        let strips = try strips("en-US")
        var output = strips[7], master = strips[8]
        #expect(!(try #require(read(output, removingHelp: true))).contains(.output))
        output.removeAll { $0[1] == "bounce" }
        #expect(read(output, removingHelp: true) == nil)
        #expect(try #require(read(master, removingHelp: true)).allSatisfy { $0 == .other })
        master.removeAll { $0[1] == "dim" }
        #expect(read(master, removingHelp: true) == nil)
        // 2026-09-09-inspector-strip-children-en.json
        let pair = [["AXButton", "midi assign knob"], ["AXSlider", "midi assign knob"]]
        var external = [["AXPopUpButton", "group"]] + pair + pair
        #expect(try #require(read(external)).allSatisfy { $0 == .other })
        external.removeLast()
        #expect(read(external) == nil)
        var instrument = strips[4]
        let midi = try #require(instrument.firstIndex { $0[1] == "MIDI plug-in" })
        // An unmeasured loaded effect group must not become an instrument or audio insert.
        instrument.insert(["AXGroup", "group content"], at: midi + 1)
        #expect(read(instrument, removingHelp: true) == nil)
        instrument.remove(at: midi + 1)
        instrument.remove(at: midi)
        #expect(read(instrument, removingHelp: true) == nil)
    }

    @Test func twoSendsNeedTwoPairedKnobs() throws {
        var rows = try strips("en-US")[0]
        let i = try #require(rows.firstIndex { $0[1] == "send button" }) + 1
        let knob = ["AXSlider", "send knob", "Send Level knob."]
        rows.insert(contentsOf: [["AXGroup", "B256"], ["AXGroup", "B255"], knob, knob], at: i)
        #expect(read(rows, removingHelp: true) == read(rows))
        rows.remove(at: i + 3)
        #expect(read(rows, removingHelp: true) == nil)
    }

    @Test func onlyUnambiguousRoutingMenusAuthorizeChoices() {
        let kind = AccessibilityChannel.routingMenuKind
        let send = ["No Send", "Post Pan", "Post Fader", "Pre Fader"]
        #expect(kind(send) == .send)
        #expect(kind(["No Output"]) == .output)
        #expect(kind(["No Input"]) == .input)
        #expect(kind(["No Input", "No Output"]) == nil)
        #expect(kind(["No Output", "Pre Fader"]) == nil)
        #expect(kind(send + ["No Input"]) == nil)
        #expect(kind(send + ["Post Pan"]) == nil)
        for i in send.indices {
            var partial = send
            partial.remove(at: i)
            #expect(kind(partial) == nil)
        }
    }
}
