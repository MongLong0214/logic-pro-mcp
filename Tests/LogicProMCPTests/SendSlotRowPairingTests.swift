import ApplicationServices
import Testing
@testable import LogicProMCP

/// Logic 13.0 (7801), 2026-12-28: strips whose child list was dumped after each creation and removal of a Send.
/// `e` is an empty Send button, a digit the group of that bus, `k` and a digit its knob, `a` the automation row.
@Suite struct SendSlotRowPairingTests {
    private struct Strip {
        let builder = FakeAXRuntimeBuilder()
        let strip: AXUIElement
        private(set) var parts: [String: AXUIElement] = [:]

        /// Logic draws the knob of a pre-fader Send before its group, on the same row.
        init(_ layout: [String], framed: Bool = true, pre: Set<String> = []) {
            strip = builder.element(1)
            builder.setRole(strip, kAXLayoutItemRole as String)
            var children: [AXUIElement] = []
            // The groups are drawn in list order, 21 points apart; a knob is drawn on its own group's row.
            let order = layout.filter { Int($0) != nil }
            for (offset, token) in layout.enumerated() {
                let element = builder.element(10 + offset * 10)
                parts[token] = element
                children.append(element)
                switch token {
                case "e":
                    builder.setRole(element, kAXButtonRole as String)
                    builder.setAttribute(element, kAXHelpAttribute as String, "Send slot. Route the signal to an aux channel strip.")
                case "a", _ where Int(token) != nil:
                    builder.setRole(element, kAXGroupRole as String)
                    builder.setAttribute(element, kAXDescriptionAttribute as String, token == "a" ? "Read" : "Bus \(token)")
                    let box = builder.element(11 + offset * 10), list = builder.element(12 + offset * 10)
                    builder.setRole(box, kAXCheckBoxRole as String)
                    builder.setAttribute(box, kAXValueAttribute as String, 0)
                    builder.setRole(list, kAXButtonRole as String)
                    builder.setChildren(element, [box, list])
                    builder.setAttribute(element, kAXParentAttribute as String, strip)
                    let row = order.firstIndex(of: token).map { 617 - 21 * CGFloat($0) } ?? 706
                    if framed { place(element, CGRect(x: pre.contains(token) ? 515 : 497, y: row, width: token == "a" ? 66 : 48, height: 22)) }
                default:
                    let bus = String(token.dropFirst())
                    builder.setRole(element, kAXSliderRole as String)
                    builder.setAttribute(element, kAXHelpAttribute as String, "Send Level knob. Drag vertically to control the amount of signal.")
                    builder.setAttribute(element, kAXValueAttribute as String, Double(bus)! * 100)
                    builder.setAttribute(element, kAXValueDescriptionAttribute as String, "-\(bus).0")
                    if framed, let row = order.firstIndex(of: bus) {
                        place(element, CGRect(x: pre.contains(bus) ? 497 : 545, y: 619 - 21 * CGFloat(row), width: 18, height: 18))
                    }
                }
            }
            builder.setChildren(strip, children)
        }

        func place(_ element: AXUIElement, _ frame: CGRect) {
            var origin = frame.origin, size = frame.size
            builder.setAttribute(element, kAXPositionAttribute as String, AXValueCreate(.cgPoint, &origin)!)
            builder.setAttribute(element, kAXSizeAttribute as String, AXValueCreate(.cgSize, &size)!)
        }

        struct Reading {
            var buses: [String?] = [], levels: [Double?] = []
            var controls: [AXLogicProElements.AssignedSendMenuControl] = []
            var clusters: [([Int], [AXUIElement])] = []
        }

        func read(_ runtime: AXHelpers.Runtime? = nil) -> Reading? {
            var reading = Reading()
            guard let slots = AXLogicProElements.sendSlotObservations(
                in: strip, runtime: runtime ?? builder.makeAXRuntime(),
                observingAssignedGroup: { reading.controls.append($0) },
                observingClusteredKnobs: { reading.clusters.append(($0, $1)) }
            ) else { return nil }
            reading.buses = slots.map { $0.state == .observedEmpty ? nil : $0.destinationDisplay ?? "?" }
            reading.levels = slots.map(\.levelRaw)
            return reading
        }
    }

    @Test("one Send is read with its own knob wherever Logic lists that knob", arguments: [
        ["a", "e", "1", "k1"],
        ["k1", "a", "e", "1"],
        ["a", "e", "1", "e", "e", "k1"],
        ["a", "e", "e", "1", "e", "k1"],
    ])
    func oneSend(layout: [String]) throws {
        let strip = Strip(layout), reading = try #require(strip.read())
        let slots = layout.filter { $0 == "e" || $0 == "1" }
        #expect(reading.buses == slots.map { $0 == "e" ? nil : "Bus 1" })
        #expect(reading.levels == slots.map { $0 == "e" ? nil : 100 })
        #expect(reading.controls.count == 1 && reading.clusters.isEmpty)
        #expect(CFEqual(try #require(reading.controls.first?.group), try #require(strip.parts["1"])))
        #expect(CFEqual(try #require(reading.controls.first?.level), try #require(strip.parts["k1"])))
        #expect(strip.builder.setCalls.isEmpty && strip.builder.actionCalls.isEmpty)
    }

    @Test(arguments: [1, 2, 7], [false, true])
    func bottomSends(empty: Int, preFader: Bool) throws {
        let gap = Array(repeating: "e", count: empty)
        for above in [[String](), ["e", "3", "k3"]] {
            for bottom in [["1", "k1"], ["k1", "1"], ["2", "1", "k2", "k1"], ["2", "k2", "1", "k1"],
                           ["k1", "2", "1", "k2"], ["k2", "k1", "2", "1"], ["k2", "2", "k1", "1"]] {
                let layout = ["a"] + above + gap + bottom
                let strip = Strip(layout, pre: preFader ? ["1", "2"] : [])
                let slots = layout.filter { $0 == "e" || Int($0) != nil }
                let reading = try #require(strip.read())
                #expect(reading.buses == slots.map { $0 == "e" ? nil : "Bus \($0)" })
                #expect(reading.controls.map(\.ordinal) == slots.indices.filter { slots[$0] != "e" })
                let census = try #require(AXLogicProElements.sendLevelCensus(in: strip.strip, runtime: strip.builder.makeAXRuntime()))
                #expect(census.slots.map(\.levelRaw) == slots.map { Double($0).map { $0 * 100 } })
                for (ordinal, bus) in slots.enumerated() where bus != "e" {
                    #expect(CFEqual(try #require(census.knobs[ordinal]), try #require(strip.parts["k" + bus])))
                }
            }
        }
    }

    @Test func buttonKnobNeedsNoOrphanGroup() throws {
        #expect(Strip(["e", "e", "k1", "1"], framed: false).read() == nil)
        #expect(Strip(["a", "e", "k1", "1", "2"]).read() == nil)
        let legacy = try #require(Strip(["e", "k1", "e"], framed: false).read())
        #expect(legacy.levels == [100, nil])
        #expect(Strip(["a", "1", "e", "e", "k1"], framed: false).read() == nil)
        let displaced = try #require(Strip(["a", "1", "e", "e", "k1"]).read())
        #expect(displaced.buses == ["Bus 1", nil, nil])
    }

    /// Before this, the second layout gave Bus 1 the knob of Bus 3.
    @Test("several Sends are all listed, and each knob stays with its own row", arguments: [
        ["a", "e", "3", "2", "1", "k3", "k2", "k1"],
        ["a", "e", "3", "e", "1", "k3", "k1"],
        ["a", "e", "2", "3", "e", "1", "k2", "k3", "k1"],
        ["a", "e", "2", "e", "e", "1", "k2", "k1"],
        ["a", "e", "3", "2", "e", "e", "e", "k3", "k2"],
        ["k1", "a", "e", "2", "1", "k2"],
        ["k2", "k1", "a", "e", "2", "1"],
    ])
    func severalSends(layout: [String]) throws {
        let strip = Strip(layout), reading = try #require(strip.read())
        let slots = layout.filter { $0 == "e" || Int($0) != nil }
        #expect(reading.buses == slots.map { $0 == "e" ? nil : "Bus \($0)" })
        #expect(reading.levels.allSatisfy { $0 == nil })
        #expect(reading.controls.allSatisfy { $0.level == nil })
        let cluster = try #require(reading.clusters.first)
        #expect(reading.clusters.count == 1)
        #expect(cluster.0 == slots.indices.filter { slots[$0] != "e" })
        let own = try slots.filter { $0 != "e" }.map { try #require(strip.parts["k" + $0]) }
        #expect(cluster.1.count == own.count && zip(cluster.1, own).allSatisfy { CFEqual($0, $1) })
    }

    /// Logic 13.0 (7801), 2026-12-29, 38 tracks: `e, Bus 1, e, k1`, group x807-855 and knob x789-807.
    @Test("a pre-fader Send is read with the knob before it on its row", arguments: [Set(["1"]), ["1", "3"], ["3"]])
    func preFaderSends(pre: Set<String>) throws {
        let one = try #require(Strip(["a", "e", "1", "e", "k1"], pre: pre).read())
        #expect(one.buses == [nil, "Bus 1", nil] && one.levels == [nil, 100, nil])

        let strip = Strip(["a", "e", "3", "e", "1", "k3", "k1"], pre: pre), two = try #require(strip.read())
        #expect(two.buses == [nil, "Bus 3", nil, "Bus 1"])
        let own = [try #require(strip.parts["k3"]), try #require(strip.parts["k1"])]
        let knobs = try #require(two.clusters.first).1
        #expect(knobs.count == 2 && zip(knobs, own).allSatisfy { CFEqual($0, $1) })

        // Bus 1 has no knob: the strip is unknown, on whichever side the knobs stand.
        #expect(Strip(["a", "e", "3", "e", "1", "k3"], pre: pre).read() == nil)
    }

    /// 13.0.1, 2026-12-29: with several Sends on a strip `set_send_level_verified` refused every one of them.
    @Test("the level census gives every Send the level on its own row", arguments: [
        ["a", "e", "3", "2", "1", "k3", "k2", "k1"],
        ["a", "e", "3", "2", "1", "k1", "k2", "k3"],
        ["a", "e", "3", "e", "1", "k3", "k1"],
        ["k2", "k1", "a", "e", "2", "1"],
        ["a", "e", "1", "k1"],
    ])
    func levelsByRow(layout: [String]) throws {
        for pre in [Set<String>(), ["1"], ["2", "3"]] {
            let strip = Strip(layout, pre: pre)
            let read = try #require(AXLogicProElements.sendLevelCensus(in: strip.strip, runtime: strip.builder.makeAXRuntime()))
            let slots = layout.filter { $0 == "e" || Int($0) != nil }
            #expect(read.slots.map(\.levelRaw) == slots.map { Double($0).map { $0 * 100 } })
            #expect(read.slots.map(\.levelDescription) == slots.map { $0 == "e" ? nil : "-\($0).0" })
            #expect(read.knobs.count == slots.filter { $0 != "e" }.count)
            for (ordinal, bus) in slots.enumerated() where bus != "e" {
                #expect(CFEqual(try #require(read.knobs[ordinal]), try #require(strip.parts["k" + bus])))
            }
            #expect(strip.builder.setCalls.isEmpty && strip.builder.actionCalls.isEmpty)
        }
    }

    @Test("a knob on no row, or two on one, leave the listed Sends without levels", arguments: [
        "group_unframed", "knob_unframed", "between_rows", "same_row", "row_moves",
    ])
    func listedLevelsStayUnknown(fault: String) throws {
        let strip = Strip(["a", "e", "3", "1", "k3", "k1"])
        nonisolated(unsafe) let group = try #require(strip.parts["3"]), knob = try #require(strip.parts["k3"])
        var runtime = strip.builder.makeAXRuntime()
        switch fault {
        case "group_unframed": strip.builder.setAttribute(group, kAXSizeAttribute as String, "unread")
        case "knob_unframed": strip.builder.setAttribute(knob, kAXPositionAttribute as String, "unread")
        case "between_rows": strip.place(knob, CGRect(x: 545, y: 608, width: 18, height: 18))
        case "same_row": strip.place(knob, CGRect(x: 545, y: 598, width: 18, height: 18))
        default:
            let moves = Counter()
            runtime = strip.builder.makeAXRuntime(attributeValueHandler: { element, attribute in
                guard CFEqual(element, group), attribute == kAXPositionAttribute as String, moves.next() > 1 else { return nil }
                var point = CGPoint(x: 497, y: 596)
                return .some(AXValueCreate(.cgPoint, &point)!)
            }, setAttributeHandler: nil, performActionHandler: nil)
        }
        let read = try #require(AXLogicProElements.sendLevelCensus(in: strip.strip, runtime: runtime))
        #expect(read.slots.count == 3 && read.slots.allSatisfy { $0.levelRaw == nil && $0.levelDescription == nil })
        #expect(read.knobs.isEmpty)
    }

    @Test("a strip publishes the row levels, and its own slots stay as they are compared")
    func publishedLevels() throws {
        var strip = ChannelStripState(trackIndex: 0)
        strip.sendSlots = [.init(ordinal: 0, state: .observedEmpty), .init(ordinal: 1, state: .occupiedUnknownDestination)]
        strip.sendRowLevels = [1: .init(ordinal: 1, state: .occupiedUnknownDestination, levelRaw: 5, levelDescription: "-12.0")]
        #expect(strip.withRowLevels.sendSlots?.map(\.levelDB) == [nil, "-12.0"])
        let slots = try #require(strip.sendSlots)
        #expect(slots.allSatisfy { $0.levelRaw == nil })
    }

    @Test("a displaced list that the rows do not settle is unknown, never a neighbour's knob", arguments: [
        "no_frames", "group_unframed", "knob_unframed", "between_rows", "same_row", "knob_missing", "group_missing", "row_moves", "knob_unread",
    ])
    func unsettledRowsRefuse(fault: String) throws {
        var layout = ["a", "e", "3", "e", "1", "k3", "k1"]
        if fault == "knob_missing" { layout.removeLast() }
        if fault == "group_missing" { layout.remove(at: 4) }
        let strip = Strip(layout, framed: fault != "no_frames")
        nonisolated(unsafe) let group = try #require(strip.parts["3"]), knob = try #require(strip.parts["k3"])
        var runtime: AXHelpers.Runtime?
        switch fault {
        case "group_unframed": strip.builder.setAttribute(group, kAXSizeAttribute as String, "unread")
        case "knob_unframed": strip.builder.setAttribute(knob, kAXPositionAttribute as String, "unread")
        case "between_rows": strip.place(knob, CGRect(x: 545, y: 608, width: 18, height: 18))
        case "same_row": strip.place(knob, CGRect(x: 545, y: 598, width: 18, height: 18))
        case "row_moves":
            let moves = Counter()
            let builder = strip.builder
            runtime = builder.makeAXRuntime(attributeValueHandler: { element, attribute in
                guard CFEqual(element, group), attribute == kAXPositionAttribute as String, moves.next() > 1 else { return nil }
                var point = CGPoint(x: 497, y: 596)
                return .some(AXValueCreate(.cgPoint, &point)!)
            }, setAttributeHandler: nil, performActionHandler: nil)
        case "knob_unread":
            runtime = strip.builder.makeAXRuntime(attributeValueResultHandler: { element, attribute in
                CFEqual(element, knob) && attribute == kAXHelpAttribute as String ? .failure(.init(raw: AXError.cannotComplete.rawValue)) : nil
            }, setAttributeHandler: nil, performActionHandler: nil)
        default: break
        }
        #expect(strip.read(runtime) == nil)
    }

    /// Reading the help of the volume or pan slider can move the focus.
    @Test("a slider that is not on a Send row is never asked for its help", arguments: [
        ["v", "a", "e", "1", "k1", "w"], ["k1", "v", "a", "e", "1"], ["v", "a", "e", "3", "e", "1", "k3", "k1", "w"],
    ])
    func otherSlidersAreNotAsked(layout: [String]) throws {
        let strip = Strip(layout.filter { !["v", "w"].contains($0) })
        var children = AXHelpers.getChildren(strip.strip, runtime: strip.builder.makeAXRuntime())
        let sliders = [strip.builder.element(901), strip.builder.element(902)]
        for (name, slider) in zip(["v", "w"], sliders) {
            strip.builder.setRole(slider, kAXSliderRole as String)
            strip.place(slider, CGRect(x: 497, y: 750, width: 20, height: 200))
            if let index = layout.firstIndex(of: name) { children.insert(slider, at: index) }
        }
        strip.builder.setChildren(strip.strip, children)
        nonisolated(unsafe) let asked = sliders
        let reads = Counter()
        let runtime = strip.builder.makeAXRuntime(attributeValueHandler: { element, attribute in
            if attribute == kAXHelpAttribute as String, asked.contains(where: { CFEqual($0, element) }) { _ = reads.next() }
            return nil
        }, setAttributeHandler: nil, performActionHandler: nil)
        AXLogicProElements.StripSlots.$readingScalarHelp.withValue(false) { #expect(strip.read(runtime) != nil) }
        #expect(reads.next() == 1)
    }

    private final class Counter: @unchecked Sendable {
        private var count = 0
        func next() -> Int { count += 1; return count }
    }
}
