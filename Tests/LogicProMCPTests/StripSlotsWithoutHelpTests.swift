@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

// Logic 13.0 (7801), 2026-12-25. Every direct child in the two Inspector
// strips and seven Mixer strips. Only role, description and Help title remain.
struct StripSlotsWithoutHelpTests {
    private typealias AX = AXLogicProElements
    private typealias Rows = [[String]]

    private func strips(_ locale: String, surface: String = "strip") throws -> [Rows] {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/AX/logic-13-\(surface)-\(locale).json")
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
        // The MIDI Effects row hidden: measured on 13.0.1 (logic-13-instrument-en-US.json).
        instrument.remove(at: midi)
        #expect(read(instrument, removingHelp: true) == read(instrument))
        #expect(!(try #require(read(instrument))).contains(.input))
        // The instrument's row hidden too: an audio strip whose input is hidden looks the same.
        instrument.remove(at: midi - 1)
        #expect(read(instrument, removingHelp: true) == nil)
    }

    // probe_2048_strips.py, Logic 13.0.1: a software instrument's strip with its instrument loaded or empty, the
    // MIDI Effects or Instrument row hidden, without and with a Compressor.
    private func instrumentStrips(_ locale: String) throws -> [String: Rows] {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/AX/logic-13-instrument-\(locale).json")
        return try JSONDecoder().decode([String: Rows].self, from: Data(contentsOf: file))
    }

    @Test func everyInstrumentStripAgreesWithEnglishHelp() throws {
        let en = try instrumentStrips("en-US"), it = try instrumentStrips("it-IT")
        try #require(en.count == 10 && it.count == 5)
        for (name, rows) in en {
            let expected = try #require(read(rows))
            #expect(expected.contains(.output) && expected.contains(.audioEffect) && !expected.contains(.input), "\(name)")
            #expect(read(rows, removingHelp: true) == expected, "\(name)")
        }
        for (name, rows) in it { #expect(read(rows) == read(try #require(en[name])), "\(name)") }
    }

    @Test func aButtonInTheInstrumentRowIsKnownByItsNameOnly() throws {
        let strips = try instrumentStrips("en-US")
        for name in ["empty-hidden before", "empty-shown before", "empty-hidden after_insert"] {
            var rows = try #require(strips[name])
            let slot = try #require(rows.firstIndex { $0[1] == "Instrument" })
            // An input slot whose channel mode is missing.
            for label in ["Input 1", "Bus 3", "My Synth", ""] {
                rows[slot][1] = label
                #expect(read(rows, removingHelp: true) == nil, "\(name) \(label)")
            }
            rows[slot][1] = "Inst"      // Spanish
            #expect(read(rows, removingHelp: true) != nil, "\(name)")
            rows.insert(rows[slot], at: slot)
            #expect(read(rows, removingHelp: true) == nil, "\(name) twice")
        }
        // A setting may carry the word.
        var loaded = try #require(strips["loaded-hidden before"])
        loaded[loaded.count - 1][1] = "Instrument"
        #expect(read(loaded, removingHelp: true) == read(loaded))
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

    // recinsp.log (bin24) at 17.28, 21.61 and 23.43 seconds.
    @Test func measuredItalianInspectorOrdersPreserveEveryOffset() throws {
        let snapshots = try strips("it-IT", surface: "inspector")
        try #require(snapshots.count == 3)
        let expected: [String: AX.StripSlot] = [
            "Uscita stereo": .output, "pulsante invia": .send, "plugin audio": .audioEffect,
            "Plugin MIDI": .midiEffect
        ]
        for rows in snapshots {
            let kinds = try #require(read(rows))
            #expect(kinds == rows.map { expected[$0[1]] ?? .other })
            for index in rows.indices where rows[index][1].hasPrefix("indicatore libreria,") {
                var changed = rows
                changed[index] = ["AXButton", "indicatore libreria extra, Piano"]
                #expect(read(changed) == nil)
                changed[index] = ["AXGroup", rows[index][1]]
                #expect(read(changed) == nil)
            }
        }
    }

    @Test func inspectorUsesListAncestryWhileLibraryIndicatorsMove() throws {
        let b = FakeAXRuntimeBuilder()
        let window = b.element(1), list = b.element(2), group = b.element(3), area = b.element(4)
        let inspector = b.element(5), mixer = b.element(6)
        b.setRole(list, kAXListRole as String)
        b.setRole(group, kAXGroupRole as String)
        b.setRole(area, kAXLayoutAreaRole as String)
        b.setChildren(window, [mixer, list])
        b.setChildren(list, [group])
        b.setChildren(group, [area])
        b.setChildren(area, [inspector])
        let rows = try strips("it-IT")[4]
        let indicator = ["AXButton", "indicatore libreria, Piano"]
        func install(_ strip: AXUIElement, base: Int, rows: Rows) {
            b.setRole(strip, kAXLayoutItemRole as String)
            b.setChildren(strip, rows.enumerated().map { index, row in
                let child = b.element(base + index)
                b.setRole(child, row[0])
                b.setAttribute(child, kAXDescriptionAttribute, row[1])
                if row[1] == "nome" { b.setAttribute(child, kAXValueAttribute, "Studio Grand") }
                b.setChildren(child, [])
                return child
            })
        }
        install(mixer, base: 100, rows: rows + [indicator])
        let snapshots = try strips("it-IT", surface: "inspector")
        for (index, snapshot) in ([rows] + snapshots).enumerated() {
            install(inspector, base: 200 + 100 * index, rows: snapshot)
            let runtime = b.makeAXRuntime()
            let found = try #require(AX.inspectorChannelStrip(named: "Studio Grand", in: window,
                settleAttempts: 1, runtime: runtime))
            #expect(CFEqual(found, inspector))
            #expect(AX.reading(fromSlotKinds: AX.slotKinds(in: found, runtime: runtime)) == .instrumentFamily)
        }
    }

    @Test func onlyCompleteAbsenceAllowsPosition() throws {
        let b = FakeAXRuntimeBuilder()
        let rows = try strips("it-IT")[0]
        let children = rows.enumerated().map { index, row in
            let child = b.element(100 + index)
            b.setRole(child, row[0])
            b.setAttribute(child, kAXDescriptionAttribute, row[1])
            return child
        }
        let runtime = b.makeAXRuntime()
        let kinds = try #require(AX.StripSlots(children, runtime: runtime)?.positions)
        #expect(kinds.contains(.output))
        // A population leaves out the sliders' Help. The buttons' missing Help is evidence enough.
        try AX.StripSlots.$readingScalarHelp.withValue(false) {
            for exhaustive in [false, true] {
                let slots = try #require(AX.StripSlots(children, runtime: runtime, requireAllHelp: exhaustive))
                #expect(slots.positions == kinds)
                #expect(zip(children, slots.helps).allSatisfy {
                    ($1 == .notAsked) == (AXHelpers.getRole($0, runtime: runtime) == kAXSliderRole as String)
                })
                for (child, kind) in zip(children, kinds) {
                    let found = try #require(slots.kind(child, runtime: runtime))
                    #expect(found == kind)
                }
            }
            let button = try #require(children.first { AXHelpers.getRole($0, runtime: runtime) == kAXButtonRole as String })
            b.setAttribute(button, kAXHelpAttribute, "Send slot. Text.")
            let slots = try #require(AX.StripSlots(children, runtime: runtime))
            #expect(slots.positions == nil)
        }
        b.setAttribute(children[0], kAXHelpAttribute, "Name field.")
        let probe = try #require(AX.StripSlots(children, runtime: runtime))
        #expect(probe.helps.count == 1)
        #expect(probe.positions == nil)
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
