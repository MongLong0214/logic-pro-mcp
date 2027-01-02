@preconcurrency import ApplicationServices
import CryptoKit
import Foundation

extension AuxBus {
    struct Execution: Sendable {
        let session: UUID?
        let request: String
        var journal: SagaJournal? = nil
        var claim: SagaJournal.Claim? = nil
        var key = "auxbus_" + UUID().uuidString
        var hash: String? = nil
        var create = false
    }
    @TaskLocal static var execution: Execution?

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Logic may redraw any subset. A different owner with identical observable
    /// content and no distinct identifier is indistinguishable after replacement.
    /// auxDrawing proves uniqueness, callers prove the exact ordered content delta,
    /// and any surviving AX element must still occupy its mapped position.
    struct Drawing: @unchecked Sendable {
        let elements: [AXUIElement]
        let routes: [Strip]

        func held(in whole: AccessibilityChannel.WholeMixer, runtime: AXHelpers.Runtime) -> Bool {
            guard let live = whole.strips(runtime: runtime) else { return false }
            return live.elementsEqual(elements, by: { CFEqual($0, $1) })
        }

        /// Logic 13 replaces an Aux's element when another strip is made beside it, and no strip carries an
        /// AXIdentifier (#2048). A new element is still the receiver when nothing else could be it: its whole
        /// route reads as before, no other strip in either drawing has its name or its input (or leaves
        /// either unread), and the element stood nowhere in the old drawing. The caller compares its
        /// controls with the receipt.
        func retainsReceiver(_ old: Drawing, at index: Int) -> Bool {
            guard elements.indices.contains(index), old.elements.indices.contains(index),
                  routes.count == elements.count, old.routes.count == old.elements.count else { return false }
            if CFEqual(old.elements[index], elements[index]) { return true }
            if let id = old.routes[index].identifier, !id.isEmpty {
                guard routes[index].identifier == id else { return false }
                return old.routes.filter { $0.identifier == id }.count == 1 && routes.filter { $0.identifier == id }.count == 1
            }
            let route = routes[index]
            func key(_ name: String?) -> String? {
                name.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.flatMap { $0.isEmpty ? nil : $0 }
            }
            guard route.complete, route == old.routes[index], let name = key(route.name), route.inputBus != nil,
                  !old.elements.contains(where: { CFEqual($0, elements[index]) }) else { return false }
            func alone(_ drawing: Drawing) -> Bool {
                drawing.routes.indices.allSatisfy { i in
                    let other = drawing.routes[i]
                    return i == index || (key(other.name).map { $0 != name } == true
                        && other.input != .unreadable && other.input != route.input && other.inputBus != route.inputBus)
                }
            }
            return alone(old) && alone(self)
        }

        func follows(_ old: Drawing, inserted: Int? = nil, deleted: Int? = nil) -> Bool {
            let prior = old.elements.indices.filter { $0 != deleted }
            let next = elements.indices.filter { $0 != inserted }
            guard AuxBus.uniformRows(old.routes), AuxBus.uniformRows(routes), prior.count == next.count,
                  zip(prior, next).allSatisfy({ old.routes[$0].identifier == routes[$1].identifier }) else { return false }
            if let inserted, old.elements.contains(where: { CFEqual($0, elements[inserted]) }) { return false }
            return zip(prior, next).allSatisfy { previous, current in
                CFEqual(old.elements[previous], elements[current])
                    || !old.elements.contains { CFEqual($0, elements[current]) }
            }
        }
    }

    struct ReferencePreview: Sendable {
        let owner: AXMixerStripBinding.Binding
        let visible: Drawing
        let index: Int
        let all: Drawing
    }

    struct Receipt: @unchecked Sendable, Equatable {
        let id: String
        let document: String
        let window: AXUIElement
        let tracks: [Int: String]
        let bus: Int
        let via: Via
        let sourceChecks: [String]
        let session: UUID
        let headers: [AXUIElement]
        let drawing: Drawing
        let sourceIndex: Int
        let auxIndex: Int?
        let original: Strip
        let created: AuxFace?
        var outputBefore: OutputAssignment? { original.outputAssignment }

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    }
}

/// Everything on an Aux strip that a user can set there: its routing, and each control with its value.
struct AuxFace: Equatable, Sendable {
    let routing: AuxBus.Strip
    let controls: [String]
    let format: String?
    let volumeRaw: Double?
    let panRaw: Double?

    var unreadSettings: [String] {
        var missing: [String] = []
        if format == nil { missing.append("format") }
        if volumeRaw == nil { missing.append("volume") }
        if panRaw == nil { missing.append("pan") }
        return missing
    }

    // The original receipt protects the entire control census. Additional
    // typed discovery must not turn a missing secondary read into an edit.
    func matchesSettings(_ other: AuxFace, strict: Bool, extras: inout [String: Any]) -> Bool {
        let unread = Set(unreadSettings + other.unreadSettings)
        if !unread.isEmpty {
            extras["aux_settings_unread"] = unread.sorted()
            extras["aux_settings_reason"] = "No unique typed value on both readings"
            if strict { return false }
        }
        if let format, let next = other.format, format != next { return false }
        if let volumeRaw, let next = other.volumeRaw, volumeRaw != next { return false }
        if let panRaw, let next = other.panRaw, panRaw != next { return false }
        return true
    }

    var hasDirectOutput: Bool {
        switch routing.outputAssignment {
        case .stereoOutput?, .physical?: return true
        default: return false
        }
    }

    /// What differs, in words for the caller.
    func changes(to now: AuxFace) -> [String] {
        var changed = routing.changes(to: now.routing)
        if controls != now.controls {
            changed.append("controls")
            changed.append(contentsOf: Set(controls).symmetricDifference(now.controls).sorted())
        }
        return changed
    }
}

extension AccessibilityChannel {
    /// Bind positions only inside one coherent read. The caller proves the exact
    /// allowed route delta before using these elements for any subsequent action.
    static func auxDrawing(_ whole: WholeMixer, runtime: AXHelpers.Runtime, peers: AuxPeers = .init(),
                           allowPartialPeers: Bool = false) -> AuxBus.Drawing? {
        auxDrawing(runtime: runtime, peers: peers, allowPartialPeers: allowPartialPeers, strips: { whole.strips(runtime: runtime) })
    }

    static func auxDrawing(runtime: AXHelpers.Runtime, peers: AuxPeers = .init(),
                           allowPartialPeers: Bool = false,
                           isUndrawn: (AXUIElement, AuxBus.Strip) -> Bool = { _, _ in false },
                           onRefusal: ((String) -> Void)? = nil, strips: () -> [AXUIElement]?) -> AuxBus.Drawing? {
        guard let elements = strips(), !elements.isEmpty else { onRefusal?("elements_unreadable"); return nil }
        guard let routes = peers.routes(elements, runtime) else { onRefusal?("peer_changed"); return nil }
        let drawing = AuxBus.Drawing(elements: elements, routes: routes)
        guard let end = strips(), end.elementsEqual(elements, by: { CFEqual($0, $1) }) else {
            onRefusal?("elements_changed_during_read"); return nil
        }
        for i in routes.indices {
            let route = routes[i]
            guard route.complete || (route.name?.isEmpty == false &&
                (isUndrawn(elements[i], route) || (allowPartialPeers && route.input != .unreadable))) else {
                let field = route.name?.isEmpty != false ? "name" : (route.unknown.first ?? "sends")
                onRefusal?("routes[\(i)].\(field)_unreadable"); return nil
            }
            guard !elements[..<i].contains(where: { CFEqual($0, elements[i]) }) else {
                onRefusal?("elements[\(i)].duplicate"); return nil
            }
        }
        guard AuxBus.uniformRows(routes) else {
            let counts = routes.map { $0.sends?.count ?? 0 }
            let first = counts.first { $0 > 0 }
            let i = counts.firstIndex { $0 > 0 && $0 != first } ?? 0
            onRefusal?("routes[\(i)].send_rows"); return nil
        }
        return drawing
    }

    /// Include nested automation and plug-in controls. The route and editable name are
    /// compared separately, so only the two requested configuration changes can differ.
    static func auxFace(of strip: AXUIElement, runtime: AXLogicProElements.Runtime) -> AuxFace? {
        let ax = runtime.ax
        guard let tree = OwnedAuxLifecycle.Context.footprint(strip, runtime: runtime),
              let root = tree.first,
              let classification = AXLogicProElements.StripSlots(root.children, runtime: ax),
              let slots = AXLogicProElements.audioPluginInsertSlots(in: strip, runtime: ax),
              slots.allSatisfy({ $0.isEmpty }) else { return nil }
        let output = AXLogicProElements.outputSlotButton(in: strip, runtime: ax)
        var controls: [String] = []
        for node in tree.dropFirst() {
            if let output, CFEqual(node.element, output) { continue }
            guard case .text(let role)? = node.fields[kAXRoleAttribute] else { return nil }
            if role == kAXTextFieldRole as String { continue }
            if case .text(let label)? = node.fields[kAXDescriptionAttribute],
               auxMeters.contains(where: { $0.containsNormalized(label) }) { continue }
            if role == kAXSliderRole as String || role == kAXCheckBoxRole as String {
                guard node.fields[kAXValueAttribute] != nil else { return nil }
            }
            let fields = node.fields.sorted { $0.key < $1.key }.map { key, value in
                switch value {
                case .text(let text): return "\(key)=\(String(reflecting: text))"
                case .number(let number): return "\(key)=\(number)"
                }
            }
            let control = (fields + ["children=\(node.children.count)"]).joined(separator: " ")
            // Empty send buttons are Mixer padding. Occupied groups and
            // controls remain protected by the routing and control censuses.
            if role == kAXButtonRole as String, node.children.isEmpty,
               classification.kind(node.element, runtime: ax) == .send { continue }
            controls.append(control)
        }
        let formats = tree.filter { node in
            guard node.fields[kAXRoleAttribute] == .text(kAXButtonRole as String),
                  case .text(let label)? = node.fields[kAXDescriptionAttribute] else { return false }
            return AXLocalePolicy.mixerChannelModeControl.matches(label, mode: .exactStrict)
        }
        var format: String?
        if formats.count == 1, case .text(let label)? = formats[0].fields[kAXValueAttribute],
           !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { format = label }
        func scalar(_ control: AXUIElement?) -> Double? {
            guard let control, let raw: AnyObject = AXHelpers.getAttribute(control, kAXValueAttribute as String, runtime: ax)
            else { return nil }
            return AXLogicProElements.finiteCFNumber(raw)
        }
        let fader = AXLogicProElements.findVolumeFader(in: strip, runtime: ax, requireUnique: true)
        let pan = AXLogicProElements.findPanControl(in: strip, runtime: ax, requireUnique: true)
        let same = fader.map { f in pan.map { CFEqual(f, $0) } ?? false } ?? false
        return AuxFace(routing: routing(of: strip, runtime: ax), controls: controls,
            format: format, volumeRaw: same ? nil : scalar(fader), panRaw: same ? nil : scalar(pan))
    }

    private static let auxMeters = [AXLocalePolicy.mixerGainReductionMeterControl, AXLocalePolicy.mixerPeakLevelMeter]

    static func auxStopped(_ runtime: AXLogicProElements.Runtime) -> Bool {
        AXLogicProElements.readControlBarCheckboxValue(matching: AXLocalePolicy.transportPlayControl, runtime: runtime) == false
            && AXLogicProElements.readControlBarCheckboxValue(matching: AXLocalePolicy.transportRecordControl, runtime: runtime) == false
    }

    // During confirmation the slot's open AXMenu hangs off the Mixer. A
    // transport census must not descend into that menu's transient submenu
    // tree. Keep the normal Control Bar resolver and every other child read.
    static func auxStopped(in window: AXUIElement, excluding popup: MixerPopup,
                           runtime: AXLogicProElements.Runtime) -> Bool {
        struct OwnedMenu: @unchecked Sendable { let element: AXUIElement }
        let owned = OwnedMenu(element: popup.menu)
        let ax = runtime.ax
        guard AXHelpers.getRole(owned.element, runtime: ax) == kAXMenuRole as String else { return false }
        let batch: (@Sendable (AXUIElement, [String]) -> Result<[AnyObject], AXHelpers.AXStatusError>)?
        if let read = ax.attributeValuesResult {
            batch = { element, keys in
                read(element, keys).map { values in
                    guard CFEqual(element, owned.element), values.count == keys.count,
                          let index = keys.firstIndex(of: kAXChildrenAttribute as String) else { return values }
                    var chrome = values
                    chrome[index] = NSArray()
                    return chrome
                }
            }
        } else { batch = nil }
        let chrome = AXHelpers.Runtime(
            axApp: ax.axApp, attributeValue: ax.attributeValue, setAttributeValue: ax.setAttributeValue,
            children: { CFEqual($0, owned.element) ? [] : ax.children($0) },
            performAction: ax.performAction, childCount: ax.childCount,
            childrenResult: { CFEqual($0, owned.element) ? .success([]) : AXHelpers.childrenResult($0, runtime: ax) },
            attributeValueResult: ax.attributeValueResult,
            attributeValuesResult: batch,
            helpReadsAreGuarded: ax.helpReadsAreGuarded)
        guard let bar = AXLogicProElements.getControlBar(in: window, runtime: chrome) else { return false }
        let boxes = AXLogicProElements.controlBarCheckboxes(in: bar, runtime: runtime)
        return AXLogicProElements.readControlBarCheckboxValue(among: boxes, matching: AXLocalePolicy.transportPlayControl, runtime: runtime) == false
            && AXLogicProElements.readControlBarCheckboxValue(among: boxes, matching: AXLocalePolicy.transportRecordControl, runtime: runtime) == false
    }

    static func document(of window: AXUIElement, runtime: AXLogicProElements.Runtime) -> String? {
        guard case .found(let front) = AXLogicProElements.arrangeWindowRead(runtime: runtime), CFEqual(front, window),
              case .success(let document?) = AXLogicProElements.projectPickerDocumentRead(window, runtime: runtime) else { return nil }
        return document
    }

    static func auxConnectionSlot(_ via: AuxBus.Via, bus: Int, strip: AXUIElement, route: AuxBus.Strip,
                                  runtime: AXHelpers.Runtime) -> AXUIElement? {
        if via == .output { return AXLogicProElements.outputSlotButton(in: strip, runtime: runtime) }
        let live = routing(of: strip, runtime: runtime)
        guard live == route else { return nil }
        let matches = live.occupiedSends.filter { $0.destinationDisplay.flatMap(AuxBus.sendNumber) == bus }
        guard matches.count == 1 else { return nil }
        return AXLogicProElements.assignedSendMenuControl(in: strip, ordinal: matches[0].ordinal, runtime: runtime)?.list
    }

    static func auxConnectionChecks(_ via: AuxBus.Via, bus: Int, menu: AXUIElement, runtime: AXHelpers.Runtime) -> [String]? {
        guard currentOutputMenuAssignment(in: menu, runtime: runtime) == .bus(bus) else { return nil }
        return via == .output ? [] : sendMenuNonRoutingChecks(in: menu, runtime: runtime)
    }

    // Comparison only. Never use a clipped strip to identify the source, a
    // receiver, or a free bus. Keep the current send rows (including padding).
    // A new Aux outside the view counts only with the input it showed when it was drawn.
    struct AuxPeers {
        var rows: [Int: (element: AXUIElement, baseline: AuxBus.Strip)] = [:]
        var valid = true
        var unread = Set<Int>()

        static func placeholder(_ row: AuxBus.Strip) -> Bool {
            guard row.input == .unreadable, case .destination(let label) = row.output,
                  AXLocalePolicy.outputPopupOutputSubmenuTitle.matches(label, mode: .exact),
                  row.sends?.isEmpty == false, row.occupiedSends.isEmpty, row.knobs.isEmpty else { return false }
            return true
        }

        // The edge strip can lack only its input. Strips without an input can lack only
        // their output. Never treat an unclassified destination or a missing Send as paint.
        static func genericOutput(_ row: AuxBus.Strip) -> Bool {
            guard case .destination(let label) = row.output else { return false }
            return AXLocalePolicy.outputPopupOutputSubmenuTitle.matches(label, mode: .exact)
        }

        static func undrawnRoutes(_ routes: [AuxBus.Strip]) -> [Int] {
            routes.indices.filter { i in
                let row = routes[i]
                let gaps = (row.input == .unreadable ? 1 : 0) + (genericOutput(row) ? 1 : 0)
                guard gaps > 0, row.unknown.count == gaps, row.name?.isEmpty == false,
                      let sends = row.sends else { return false }
                return SendEvidence(slots: sends, clusters: row.knobs).isComplete
            }
        }

        /// Logic can take back what it had drawn while the Mixer moves: less is shown, and nothing else.
        static func lostDrawing(_ row: AuxBus.Strip, of known: AuxBus.Strip) -> Bool {
            undrawnRoutes([row]) == [0] && known.matchesPeer(row, summing: true)
        }

        // Only this incomplete reading on the same native element, or less, may recur on the way back.
        var clippedBefore: [Int: AuxBus.Strip] = [:]

        /// A strip renamed out of view keeps its old name until Logic draws it (13.0.1: the main strip of a new folder).
        /// `names`: those of the whole Mixer before the scroll. A name that none of them had is no other strip's.
        mutating func observeDrawn(_ row: AuxBus.Strip, at index: Int, element: AXUIElement, original: AuxBus.Strip,
                                   names: Set<String>? = nil) {
            guard row != original, !Self.lostDrawing(row, of: original) else { return }
            let renamed = Self.placeholder(original) && row.name.map { !$0.isEmpty && names?.contains($0) == false } == true
            guard row.name == original.name || renamed, row.identifier == original.identifier,
                  original.input == .unreadable || row.input == original.input,
                  Self.genericOutput(original) || row.output == original.output,
                  row.sameSends(as: original), rows[index].map({ $0.baseline == row }) ?? true else {
                let known = rows[index]?.baseline ?? original
                Log.info("Mixer strip \(index) changed while it was drawn: \(row.changes(to: known)) "
                    + "output \(known.output) -> \(row.output) input \(known.input) -> \(row.input)", subsystem: "ax")
                valid = false
                return
            }
            guard row.complete else { return }
            rows[index] = (element, row)
            clippedBefore[index] = original
        }

        /// The one place whose removal leaves the names as they were; nil when none or several do.
        static func insertedRow(_ now: [String?], _ before: [String?]) -> Int? {
            guard now.count == before.count + 1 else { return nil }
            let places = now.indices.filter { place in
                var rest = now
                rest.remove(at: place)
                return rest == before
            }
            return places.count == 1 ? places[0] : nil
        }

        /// The routes of the whole Mixer by name, for every name that one strip alone had.
        private(set) var census: [String: AuxBus.Strip] = [:]

        mutating func holdCensus(_ routes: [AuxBus.Strip]) {
            census = Dictionary(grouping: routes, by: { $0.name ?? "" }).filter { $0.key != "" && $0.value.count == 1 }
                .compactMapValues(\.first)
        }

        // Tracks and All can have different indices, and each view of a wide Mixer has elements of its own
        // that Logic draws by themselves (13.0.1, 60 tracks). The same native strip showing the exact clipped
        // reading from this boundary borrows its drawn slots; so does a strip that lacks only what Logic has not
        // drawn, from the one strip of its name when everything it does show agrees.
        func shownRoute(_ route: AuxBus.Strip, on element: AXUIElement) -> AuxBus.Strip {
            guard valid, !route.complete else { return route }
            for (i, clipped) in clippedBefore where clipped == route {
                if let peer = rows[i], CFEqual(peer.element, element) { return peer.baseline }
            }
            if let name = route.name, let known = census[name], known.complete, Self.lostDrawing(route, of: known) { return known }
            return route
        }

        func routingIn(_ whole: WholeMixer, _ ax: AXHelpers.Runtime) -> [AuxBus.Strip]? {
            guard let live = routes(whole.strips(runtime: ax), ax), AuxBus.uniformRows(live) else { return nil }
            return live
        }

        func routes(_ elements: [AXUIElement]?, _ ax: AXHelpers.Runtime) -> [AuxBus.Strip]? {
            guard valid, let elements else { return nil }
            var live = elements.map { routing(of: $0, runtime: ax) }
            for (i, peer) in rows where live.indices.contains(i) && CFEqual(elements[i], peer.element) {
                let row = live[i], old = peer.baseline
                if let clipped = clippedBefore[i] {
                    if row == clipped || Self.lostDrawing(row, of: old) { live[i] = old }
                    else if row != old {
                        Log.info("Mixer strip \(i) changed after it was drawn: \(row.changes(to: old)) "
                            + "output \(old.output) -> \(row.output) input \(old.input) -> \(row.input)", subsystem: "ax")
                        return nil
                    }
                    continue
                }
                guard Self.placeholder(row) else { continue }
                live[i] = .init(name: row.name, input: old.input, output: old.output,
                                sends: row.sends, knobs: row.knobs, identifier: row.identifier)
            }
            return live
        }
    }

    static func exposeRedrawnAuxPeers(_ whole: WholeMixer, expected: [AuxBus.Strip], source: Int,
                                      bus: Int, inserting: Bool = false, outputEdge: CGFloat? = nil, extras: inout [String: Any],
                                      runtime: AXLogicProElements.Runtime, timing: MixerPopupTiming,
                                      current: () -> Bool) async -> AuxPeers {
        let ax = runtime.ax
        var peers = AuxPeers()
        guard let active = whole.rebound(),
              let viewport = AXLogicProElements.elementFrame(active.mixer, runtime: ax),
              let rows = active.strips(runtime: ax), let first = rows.first,
              let frame = AXLogicProElements.elementFrame(first, runtime: ax),
              rows.count == expected.count + (inserting ? 1 : 0),
              let project = document(of: whole.window, runtime: runtime) else { return peers }
        // Logic can temporarily scroll to the source during a redraw. Scroll To
        // Outputs restores the pre-write trailing edge, even across an insertion.
        let leftClipped = frame.maxX <= viewport.minX
        let lastFrame = rows.last.flatMap { AXLogicProElements.elementFrame($0, runtime: ax) }
        let shift: CGFloat
        if leftClipped, let outputEdge, let lastFrame {
            shift = outputEdge - lastFrame.maxX
        } else { shift = 0 }
        var newlyClipped = Set<Int>()
        let clipped = rows.indices.filter { i in
            guard let rect = AXLogicProElements.elementFrame(rows[i], runtime: ax) else { return false }
            if rect.maxX <= viewport.minX || rect.minX >= viewport.maxX { return true }
            if rect.maxX + shift <= viewport.minX { newlyClipped.insert(i) }
            return false
        }
        guard !clipped.isEmpty else { return peers }
        var inserted: Int?, undrawn: Int?
        if inserting {
            let readers = rows.indices.filter { i in
                busNumber(feeding: AXLogicProElements.inputSlotReading(in: rows[i], runtime: ax)) == bus
            }
            if readers.count == 1 { inserted = readers[0] }
            else if readers.isEmpty, let place = AuxPeers.insertedRow(rows.map { routing(of: $0, runtime: ax).name }, expected.map(\.name)),
                    clipped.contains(place), AuxPeers.placeholder(routing(of: rows[place], runtime: ax)) {
                // The new Aux stands outside the view and shows no input until it is drawn (13.0.1, 12-28).
                inserted = place; undrawn = place
            } else { return peers }
        }
        for i in clipped where i != inserted {
            let old = i - (inserted.map { $0 < i } == true ? 1 : 0)
            guard old != source, expected[old].inputBus != bus else { continue }
            let row = routing(of: rows[i], runtime: ax)
            guard AuxPeers.placeholder(row), row.name == expected[old].name,
                  row.identifier == expected[old].identifier, row.sameSends(as: expected[old]) else { continue }
            peers.rows[i] = (rows[i], expected[old])
        }
        guard !peers.rows.isEmpty || undrawn != nil,
              let selected: [AXUIElement] = AXHelpers.getAttribute(active.mixer, kAXSelectedChildrenAttribute as String, runtime: ax)
        else { return AuxPeers() }

        // Retain live evidence for drawn strips that the return trip will hide.
        // Never substitute a receipt for a strip that differed while visible.
        for i in newlyClipped where i != inserted {
            let old = i - (inserted.map { $0 < i } == true ? 1 : 0)
            guard old != source, expected[old].inputBus != bus else { continue }
            let read = routing(of: rows[i], runtime: ax)
            guard read == expected[old] else {
                peers.valid = false
                extras["changed_peer"] = i
                return peers
            }
            peers.rows[i] = (rows[i], read)
        }

        func item(_ label: AXLocalePolicy.LabelSet, in menu: AXUIElement) -> AXUIElement? {
            guard case .success(let children) = AXHelpers.childrenResult(menu, runtime: ax) else { return nil }
            var match: AXUIElement?
            for child in children {
                guard let role = AXHelpers.getRole(child, runtime: ax) else { return nil }
                guard role == kAXMenuItemRole as String else { continue }
                guard let title = AXHelpers.getTitle(child, runtime: ax) else { return nil }
                if label.matches(title, mode: .exact) {
                    guard match == nil else { return nil }
                    match = child
                }
            }
            return match
        }
        func held() -> Bool {
            guard let live = whole.rebound(), CFEqual(live.mixer, active.mixer),
                  CFEqual(live.pane, active.pane), let strips = live.strips(runtime: ax),
                  strips.elementsEqual(rows, by: { CFEqual($0, $1) }),
                  document(of: whole.window, runtime: runtime) == project else { return false }
            return (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil
        }
        var unread = Set(peers.rows.keys).subtracting(newlyClipped)
        if let undrawn { unread.insert(undrawn) }
        var moved = false
        /// Takes what this end of the Mixer shows. Nil while something is still unread.
        func readShown() -> Bool? {
            guard held() else { return false }
            if let undrawn, unread.contains(undrawn) {
                let read = routing(of: rows[undrawn], runtime: ax)
                if read.inputBus == bus {
                    peers.rows[undrawn] = (rows[undrawn], read)
                    unread.remove(undrawn)
                } else if read.input != .unreadable {
                    peers.valid = false
                    extras["changed_peer"] = undrawn
                    return false
                }
            }
            for (i, peer) in peers.rows where i != undrawn {
                let read = routing(of: peer.element, runtime: ax)
                if AuxPeers.placeholder(read), read.name == peer.baseline.name,
                   read.identifier == peer.baseline.identifier { continue }
                if read != peer.baseline {
                    peers.valid = false
                    extras["changed_peer"] = i
                    return false
                }
                peers.rows[i] = (peer.element, read)
                unread.remove(i)
            }
            return unread.isEmpty ? true : nil
        }
        func visit() async -> Bool {
            var stage = "initial"
            defer {
                if stage != "complete" { Log.info("Aux clipped strip read stopped at \(stage)", subsystem: "ax") }
            }
            let audio = AXLocalePolicy.mixerTypeFilterAudio
            let outputs = AXLocalePolicy.mixerScrollToOutputsMenuItem
            let stops = leftClipped ? [audio, outputs] : [outputs, audio]
            for (step, label) in stops.enumerated() {
                stage = label.canonical + " view"
                guard current(), held(), OperationTraceContext.canPrepareMenu,
                      let view = mixerMenuButton(AXLocalePolicy.viewMenuBar, in: active.pane, runtime: ax),
                      AXHelpers.getAttribute(view.button, kAXEnabledAttribute as String, runtime: ax) as Bool? == true,
                      let menu = await MixerPopup.open(view.button, in: view.hosts, timing: timing, runtime: ax)
                else { return false }
                stage = label.canonical + " submenu"
                guard let entry = item(AXLocalePolicy.mixerScrollToMenuItem, in: menu.menu),
                      case .success(let children) = AXHelpers.childrenResult(entry, runtime: ax),
                      children.count == 1, AXHelpers.getRole(children[0], runtime: ax) == kAXMenuRole as String,
                      let leaf = item(label, in: children[0]),
                      AXHelpers.getAttribute(leaf, kAXEnabledAttribute as String, runtime: ax) as Bool? == true,
                      held(), menu.isOpen(runtime: ax), OperationTraceContext.canPrepareMenu else {
                    _ = await menu.close(timing: timing, runtime: ax)
                    return false
                }
                stage = label.canonical + " close"
                moved = true
                _ = AXHelpers.performAction(leaf, kAXPressAction as String, runtime: ax)
                guard await menu.close(chosen: true, timing: timing, runtime: ax) else { return false }
                if step == 0 || undrawn.map(unread.contains) == true {
                    _ = await poll(timing.popup, every: timing.poll, readShown)
                }
            }
            stage = "restore"
            guard held(), current() else { return false }
            var attempted = false
            let restored = await poll(timing.popup, every: timing.poll) { () -> Bool? in
                guard let now: [AXUIElement] = AXHelpers.getAttribute(active.mixer, kAXSelectedChildrenAttribute as String, runtime: ax)
                else { return nil }
                guard now.elementsEqual(selected, by: { CFEqual($0, $1) }) else {
                    if !attempted, held(), current() {
                        attempted = true
                        _ = AXHelpers.setAttribute(active.mixer, kAXSelectedChildrenAttribute as String, selected as CFArray, runtime: ax)
                    }
                    return nil
                }
                guard let rect = AXLogicProElements.elementFrame(first, runtime: ax),
                      rect.minY == frame.minY, rect.minX == frame.minX + shift,
                      shift == 0 || rows.last.flatMap({ AXLogicProElements.elementFrame($0, runtime: ax) })?.maxX == outputEdge
                else { return nil }
                return true
            }
            stage = "complete"
            return restored == true
        }
        let restored = await visit()
        extras["mixer_scroll_restored"] = restored && extras["mixer_origin_before"] == nil
        // Scroll To reaches only the two ends of the Mixer, so a place between them cannot be brought back. That is
        // where the Mixer stands, not what the routes are: it is reported and does not make a read route doubtful.
        if moved && !restored {
            if !held() { peers.valid = false }
            extras["mixer_origin_before"] = extras["mixer_origin_before"] ?? [Double(frame.minX), Double(frame.minY)]
            if let end = AXLogicProElements.elementFrame(first, runtime: ax) {
                extras["mixer_origin_after"] = [Double(end.minX), Double(end.minY)]
            }
        }
        peers.unread = unread
        if !unread.isEmpty {
            let prior = extras["unread_peers"] as? [Int] ?? []
            extras["unread_peers"] = unread.union(prior).sorted()
        }
        return peers
    }

    static func approvedBusHasNoSideChainConsumer(
        _ scan: (consumer: String?, unread: [String], uninspected: Bool, stock: Int)
    ) -> Bool {
        // Known selector-free stock inserts are disclosed in unread. Every
        // other gap would prevent a verified inverse after allocation.
        scan.consumer == nil && !scan.uninspected && scan.unread.count == scan.stock
    }

    static func scrollFields(_ effects: SessionPopulationObservation.UIEffects) -> [String: Any] {
        guard effects.restoration == "partially_restored", let before = effects.mixerOriginBefore,
              let after = effects.mixerOriginAfter else { return [:] }
        return ["restoration": effects.restoration, "mixer_scroll_restored": false,
                "mixer_origin_before": before, "mixer_origin_after": after]
    }

    /// One round trip per census. Only the slots still waiting for paint are polled.
    static func readMixerRoutes(_ whole: WholeMixer, runtime: AXLogicProElements.Runtime, timing: MixerPopupTiming,
                                project: String?, stackRead: Bool,
                                scrollResult: (Bool, SessionPopulationObservation.UIEffects) -> Void,
                                onFailure: (HonestContract.FailureError, String, [String: Any]) -> Void
    ) async -> (AuxBus.Drawing, AuxPeers)? {
        let ax = runtime.ax
        func refuse(_ error: HonestContract.FailureError, _ hint: String) -> (AuxBus.Drawing, AuxPeers)? {
            Log.info("Mixer routes not read: \(hint)", subsystem: "ax")
            onFailure(error, hint, [:])
            return nil
        }
        func checkUnread(_ routes: [AuxBus.Strip]) -> Bool {
            guard !Task.isCancelled, OperationTraceContext.canPrepareMenu,
                  (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return false }
            let unread = routes.indices.filter { routes[$0].name?.isEmpty != false }
            guard !unread.isEmpty else { return true }
            let strips: [[String: Any]] = unread.map {
                ["strip_index": $0, "name": routes[$0].name ?? "", "unread": routes[$0].unknown]
            }
            onFailure(.routingDependencyUnknown, "Mixer strips still have unread routes.", ["strips": strips])
            return false
        }
        guard let elements = whole.strips(runtime: ax), !elements.isEmpty else {
            return refuse(.readbackUnavailable, "The Mixer did not read.")
        }
        let initial = elements.map { routing(of: $0, runtime: ax) }
        guard let end = whole.strips(runtime: ax), end.elementsEqual(elements, by: { CFEqual($0, $1) }),
              AuxBus.uniformRows(initial),
              elements.indices.allSatisfy({ i in !elements[..<i].contains { CFEqual($0, elements[i]) } }) else {
            return refuse(.readbackUnavailable, "The Mixer population or send rows did not read consistently.")
        }
        var drawn = AuxPeers()
        let names = Set(initial.compactMap(\.name))
        // An unrelated unread send must not suppress a visit to a clipped input.
        let missing = AuxPeers.undrawnRoutes(initial)
        if !missing.isEmpty,
           let view = AXLogicProElements.elementFrame(whole.mixer, runtime: ax),
           let scope = HeldSelectionAssociation(window: whole.window, logic: runtime, expectedProject: nil,
                requiresProjectReference: false, allowsSelectedChildRailEntry: true, allowsMixerGroupEntry: true,
                stackScroll: stackRead ? StackSelection(mixer: whole.mixer, runtime: runtime).flatMap {
                    $0.rail.selected.filter { $0 }.count > 1 ? $0 : nil
                } : nil),
           CFEqual(scope.mixer, whole.mixer), scope.document == project,
           scope.strips.elementsEqual(elements, by: { CFEqual($0, $1) }),
           let geometry = scope.wholeMixerGeometry(),
           geometry.frames.count == elements.count,
           missing.contains(where: { geometry.frames[$0].minX < view.minX || geometry.frames[$0].maxX > view.maxX }) {
            let recovered = await scope.recoverMixerReadability(restoring: geometry, drawingAll: true, allowHorizontalMove: true,
                unreadRoutes: { missing.filter { drawn.rows[$0] == nil } }, readShown: {
                    // Wait only for this bank, and shorter than the second in which a bar over the strips fades.
                    _ = await poll(min(timing.popup, 0.8), every: timing.poll) { () -> Bool? in
                        guard drawn.valid, (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil else { return false }
                        var pending = false
                        for i in missing where drawn.rows[i] == nil {
                            // Only what stands in the view can have been drawn by this scroll.
                            guard AXLogicProElements.elementFrame(elements[i], runtime: ax)?.intersects(view) == true else { continue }
                            drawn.observeDrawn(routing(of: elements[i], runtime: ax), at: i,
                                               element: elements[i], original: initial[i], names: names)
                            if drawn.rows[i] == nil { pending = true }
                        }
                        return pending ? nil : true
                    }
                }, referenceIsCurrent: { OperationTraceContext.canPrepareMenu },
                stoppingWhen: { (try? SessionPopulationObservation.requireOwnedAcquisition()) == nil })
            scrollResult(recovered, scope.effects)
            guard let live = whole.strips(runtime: ax), live.elementsEqual(elements, by: { CFEqual($0, $1) }) else {
                return refuse(.staleSnapshot, "The Mixer population changed during the scroll.")
            }
            // `routes` below reads every strip again and refuses one that differs from its drawn reading.
            for i in missing where drawn.rows[i] == nil {
                drawn.observeDrawn(routing(of: live[i], runtime: ax), at: i, element: live[i], original: initial[i], names: names)
            }
            guard var fresh = drawn.routes(live, ax), AuxBus.uniformRows(fresh) else {
                return refuse(.staleSnapshot, "A Mixer strip changed while reading offscreen strips.")
            }
            // A strip that was read at first can lose its drawing on the way. What it still shows has to agree.
            for i in fresh.indices where !missing.contains(i) && fresh[i] != initial[i]
                && AuxPeers.lostDrawing(fresh[i], of: initial[i]) {
                fresh[i] = initial[i]
            }
            guard initial.indices.allSatisfy({ missing.contains($0) || initial[$0] == fresh[$0] }) else {
                return refuse(.staleSnapshot, "The Mixer changed while reading offscreen strips.")
            }
            guard checkUnread(fresh) else { return nil }
            drawn.holdCensus(fresh)
            guard recovered, scope.permitsRead(), OperationTraceContext.canPrepareMenu else {
                return refuse(.readbackUnavailable, "The Mixer read could not be verified after scrolling.")
            }
            return (.init(elements: live, routes: fresh), drawn)
        }
        guard checkUnread(initial) else { return nil }
        drawn.holdCensus(initial)
        return (.init(elements: elements, routes: initial), drawn)
    }

    /// `ensure_aux_bus_verified` (#967): the return of a track, used when it is there and made when it is not. The track's
    /// send or output goes to a bus; for a bus no strip reads, Logic itself makes the Aux. A second call finds the connection and writes nothing.
    static func ensureAuxBus(
        params: [String: String], runtime: AXLogicProElements.Runtime = .production,
        timing: MixerPopupTiming = .live, requireInitialSettings: Bool = ApprovedSessionRepair.current != nil
    ) async -> ChannelResult {
        let operation = "mixer.ensure_aux_bus_verified", ax = runtime.ax
        var extras = SagaWire.sessionFields
        extras["operation"] = operation
        extras["write_attempted"] = false
        func refuse(_ error: HonestContract.FailureError, _ hint: String, _ more: [String: Any] = [:]) -> ChannelResult {
            .error(HonestContract.encodeStateC(error: error, hint: hint, extras: extras.merging(more) { $1 }))
        }
        let track = params["track"].flatMap(Int.init)
        guard AXMixerStripBinding.current != nil || (track ?? -1) >= 0,
              let via = AuxBus.Via(rawValue: params["via"] ?? "send") else {
            return refuse(.invalidParams, "ensure_aux_bus_verified needs 'track' or 'target_ref', and 'via' as send or output.")
        }
        let asked = params["bus"].flatMap(Int.init), wantedName = params["name"]
        let level = params["level_db"].flatMap(level)
        extras["via"] = via.rawValue
        if let level, let refusal = levelBetweenSteps(level, on: .send, extras: extras) { return refusal }
        guard auxStopped(runtime) else {
            return refuse(.unsupportedState, "Logic is playing or recording, or its transport did not read. Nothing was changed.")
        }

        // Resolve in the caller's view. Switching to All can replace both the
        // area and its children, and restoring the view can do it again.
        func staleReference(_ why: String) -> ChannelResult {
            refuse(.staleTargetReference, "The referenced Mixer strip could not be proved. Inspect the current Mixer and preview again.",
                   ["strip_unproved_reason": why, "mixer_view_restored": true])
        }
        let reference = AXMixerStripBinding.current
        var visible: AuxBus.Drawing?
        var visibleIndex: Int?
        var preview: AuxBus.ReferencePreview?
        if let reference {
            if let execution = AuxBus.execution, let claim = execution.claim {
                guard let proof = await execution.journal?.auxPreview(for: claim),
                      proof.owner.matches(reference) else { return staleReference("strip_preview_unavailable") }
                preview = proof
            }
            guard document(of: reference.window, runtime: runtime)?.utf8.elementsEqual(reference.document.utf8) == true,
                  case .found(let area) = AXMixerStripBinding.currentMixerLookup(in: reference.window, runtime: runtime),
                  let view = auxDrawing(runtime: ax, allowPartialPeers: true, onRefusal: { reason in
                      Log.info("Aux reference population refused: \(reason)", subsystem: "ax")
                  }, strips: {
                      AXLogicProElements.mixerChannelStripsIfCompletelyRead(in: area, runtime: ax)?.strips
                  }) else { return staleReference("strip_view_unreadable") }
            if let preview {
                guard view.routes == preview.visible.routes, view.follows(preview.visible) else {
                    return staleReference("strip_view_changed")
                }
                guard view.routes.indices.contains(preview.index),
                      view.routes.filter({ $0 == view.routes[preview.index] }).count == 1
                    || CFEqual(view.elements[preview.index], preview.visible.elements[preview.index])
                else { return staleReference("ambiguous_redrawn_source") }
                visibleIndex = preview.index
            } else {
                guard let index = reference.currentIndex(runtime: runtime), CFEqual(reference.mixer, area),
                      view.elements.indices.contains(index), CFEqual(view.elements[index], reference.strip)
                else { return staleReference("strip_reference_not_current") }
                visibleIndex = index
            }
            visible = view
        }
        let beforePopups: AXUIElement? = AXLogicProElements.appRoot(runtime: runtime).flatMap {
            AXHelpers.getAttribute($0, kAXFocusedUIElementAttribute as String, runtime: ax)
        }
        OperationTraceContext.current?.reserveMenuCleanup?()
        return await WholeMixer.withView(runtime: runtime, timing: timing, refusing: { hint, restored in
            refuse(.elementNotFound, hint, ["mixer_view_restored": restored, "aux_selection_refused": true])
        }, body: connect)

        func connect(_ whole: WholeMixer) async -> ChannelResult {
            guard let project = document(of: whole.window, runtime: runtime) else {
                return refuse(.readbackUnavailable, "The Mixer or document did not read.")
            }
            var failure: ChannelResult?
            guard let (original, drawn) = await readMixerRoutes(whole, runtime: runtime, timing: timing,
                project: project, stackRead: false,
                scrollResult: { recovered, effects in
                    extras["mixer_scroll_restored"] = recovered
                    extras.merge(scrollFields(effects)) { _, new in new }
                    ApprovedSessionRepair.current?.recordMixerScroll(effects)
                },
                onFailure: { failure = refuse($0, $1, $2) }) else {
                return failure ?? refuse(.readbackUnavailable, "The Mixer did not read.")
            }
            let elements = original.elements, before = original.routes
            AuxBus.reportUnverified(AuxBus.unverified(before), into: &extras)
            ApprovedSessionRepair.current?.recordUnverifiedMixer(before)
            let outputEdge = elements.last.flatMap { AXLogicProElements.elementFrame($0, runtime: ax) }?.maxX
            let source: Int
            if let reference, let visible, let visibleIndex {
                guard CFEqual(whole.window, reference.window), project.utf8.elementsEqual(reference.document.utf8),
                      let full = auxDrawing(whole, runtime: ax, peers: drawn, allowPartialPeers: true), full.routes == before, original.held(in: whole, runtime: ax)
                else { return staleReference("all_view_unreadable") }
                // All may interleave hidden strips. Every visible strip must
                // occur uniquely, in order, with no surviving element moved.
                // Equal routes on two peers are ordinary. In the same held
                // census each native element proves its own position. Across
                // views a retired element still needs a unique route.
                var mapped: [Int] = []
                for i in visible.routes.indices {
                    let hits = before.indices.filter { before[$0] == visible.routes[i] }
                    let held = hits.filter { CFEqual(elements[$0], visible.elements[i]) }
                    let candidates = held.isEmpty ? hits : held
                    guard candidates.count == 1, let j = candidates.first, j > (mapped.last ?? -1),
                          !elements.indices.contains(where: { $0 != j && CFEqual(elements[$0], visible.elements[i]) })
                    else { return staleReference("strip_view_mapping") }
                    mapped.append(j)
                }
                if let preview, before != preview.all.routes || !original.follows(preview.all) {
                    return staleReference("approved_mixer_changed")
                }
                source = mapped[visibleIndex]
            } else {
                var unproved = ""
                guard let requested = AXPluginTrackBinding.requestedStrip(
                    track: track ?? -1, mixer: whole.mixer, runtime: runtime, onRefusal: { unproved = $0 }),
                      before.indices.contains(requested.index), CFEqual(elements[requested.index], requested.strip) else {
                    return refuse(.elementNotFound, AXPluginTrackBinding.unprovedStripHint, ["strip_unproved_reason": unproved])
                }
                source = requested.index
            }
            let strip = elements[source]
            extras["mixer_strip_index"] = source
            guard (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil,
                  let execution = AuxBus.execution, let session = execution.session,
                  let tracks = AXLogicProElements.trackNames(runtime: runtime) else {
                return refuse(.readbackUnavailable, "A session journal and readable Arrange headers are required.")
            }
            let headers = AXLogicProElements.allTrackHeaders(runtime: runtime)
            guard headers.count == tracks.count else { return refuse(.staleSnapshot, "The Arrange headers changed.") }
            extras["idempotency_key"] = execution.key

            func current(stopped: Bool? = nil) -> Bool {
                (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil && (stopped ?? auxStopped(runtime)) && document(of: whole.window, runtime: runtime) == project
                    && AXLogicProElements.trackNames(runtime: runtime) == tracks
                    && AXLogicProElements.allTrackHeaders(runtime: runtime).elementsEqual(headers, by: { CFEqual($0, $1) })
                    && !AXLogicProElements.dialogPresenceReason(runtime: runtime).isBlocked
            }
            func unchanged(stopped: Bool? = nil) -> Bool {
                guard current(stopped: stopped), let fresh = whole.strips(runtime: ax),
                      fresh.elementsEqual(elements, by: { CFEqual($0, $1) }) else { return false }
                return drawn.routingIn(whole, ax) == before
            }

            guard AuxBus.allocationReadable(before, source: source) else {
                let missing = before.indices.filter { ($0 == source && !before[$0].complete) || before[$0].input == .unreadable }
                return refuse(.routingDependencyUnknown, "The source or a possible bus receiver did not read. Nothing was changed.",
                    ["strips": missing.prefix(10).map { ["strip_index": $0, "name": before[$0].name as Any,
                                                          "unread": before[$0].unknown] }])
            }

            // Which bus: the one asked for, or the one the return of that name reads, or a free one.
            var bus = asked
            if bus == nil, let wantedName {
                let named = before.indices.filter { before[$0].name == wantedName && before[$0].inputBus != nil }
                guard named.count <= 1 else {
                    return refuse(.ambiguousTargetName, "\(named.count) strips named '\(wantedName)' read a bus. Say which one with 'bus'. Nothing was changed.",
                                  ["buses": named.compactMap { before[$0].inputBus }])
                }
                bus = named.first.flatMap { before[$0].inputBus }
            }
            if let bus, before[source].feeds(bus) {
                let receivers = AuxBus.receivers(of: bus, in: before)
                let linked = via == .output ? before[source].outputBus == bus : before[source].sendBuses.contains(bus)
                if linked, !receivers.isEmpty {
                    guard execution.claim == nil else {
                        return refuse(.staleSnapshot, "The approved connection already exists. Preview again.")
                    }
                    guard let slot = auxConnectionSlot(via, bus: bus, strip: strip, route: before[source], runtime: ax),
                          let menu = await MixerPopup.open(slot, in: [whole.mixer], timing: timing, runtime: ax) else {
                        return refuse(.readbackUnavailable, "The existing connection could not be checked.")
                    }
                    let checked = auxConnectionChecks(via, bus: bus, menu: menu.menu, runtime: ax)
                    let closed = await menu.close(timing: timing, runtime: ax)
                    extras["menu_closed"] = closed
                    guard closed, checked != nil, unchanged() else {
                        return refuse(.staleSnapshot, "The existing connection did not verify.")
                    }
                    extras["outcome"] = "reused"
                    extras.merge(["bus": bus, "changed": false, "reused": true, "created_aux": NSNull(),
                                  "receivers": receivers.map { ["strip_index": $0, "name": before[$0].name as Any] }]) { $1 }
                    return .success(HonestContract.encodeStateA(extras: extras))
                }
                if linked {
                    return refuse(.busHasNoReceiver, "The track already goes to bus \(bus), but no strip reads that bus. Take another bus. Nothing was changed.", ["bus": bus])
                }
            }
            if ApprovedSessionRepair.current != nil, let bus {
                let scan = await sideChainConsumers(bus, in: original, whole: whole, document: project,
                    runtime: runtime, timing: timing)
                if !scan.unread.isEmpty { extras["side_chain_unread"] = scan.unread }
                if let consumer = scan.consumer { extras["side_chain_consumer"] = consumer }
                guard approvedBusHasNoSideChainConsumer(scan) else {
                    Log.info("Allocation side chain refusal: consumer=\(scan.consumer ?? "none") stock=\(scan.stock) uninspected=\(scan.uninspected) readings=\(scan.unread)", subsystem: "saga")
                    return refuse(.routingDependencyUnknown, "A sidechain uses this bus or could not be checked.")
                }
                guard unchanged() else {
                    return refuse(.staleSnapshot, "The project, headers or Mixer changed during the side chain scan.")
                }
            }

            // The slot menu shows which busses Logic itself gives a strip's name to, so the free one is chosen with it open.
            let slot: AXUIElement?
            switch via {
            case .output: slot = AXLogicProElements.outputSlotButton(in: strip, runtime: ax)
            case .send:
                var empty: [AXUIElement] = []
                _ = AXLogicProElements.sendSlotObservations(in: strip, runtime: ax, observingEmptySlot: { empty.append($0.control) })
                // On an entirely empty strip the last row avoids adding a row across the Mixer (#1618).
                slot = before[source].occupiedSends.isEmpty ? empty.last : empty.first
            }
            guard let slot else {
                return refuse(.elementNotFound, via == .send ? "This strip has no empty send slot. Nothing was changed." : "This strip has no output slot. Nothing was changed.")
            }
            return await ControlSelection.protectAux(in: whole, drawing: original, source: source,
                runtime: runtime, write: perform)

            func perform(_ alone: (AXUIElement, AXUIElement) -> Bool) async -> ChannelResult {
            guard let popup = await MixerPopup.open(slot, in: [whole.mixer], timing: timing, runtime: ax) else {
                return refuse(.elementNotFound, "The slot opened no menu. Nothing was changed.")
            }
            func leave(_ error: HonestContract.FailureError, _ hint: String, _ more: [String: Any] = [:]) async -> ChannelResult {
                let closed = await popup.close(timing: timing, runtime: ax)
                return refuse(error, hint + " Nothing was changed.", more.merging(["menu_closed": closed]) { $1 })
            }
            guard let offered = busMenuEntries(in: popup.menu, runtime: ax), !offered.isEmpty else {
                return await leave(.readbackUnavailable, "The slot's menu did not read whole.")
            }
            if bus == nil { bus = AuxBus.free(in: before, offered: offered) }
            guard let bus else { return await leave(.unsupportedState, "Every bus is in use.") }
            extras["bus"] = bus
            let receivers = AuxBus.receivers(of: bus, in: before)
            let creating = receivers.isEmpty
            if creating, let token = params["output"], case .bus(let destination)? = OutputAssignment(token: token),
               AuxBus.receivers(of: destination, in: before).isEmpty {
                return await leave(.busHasNoReceiver, "The requested Aux output would need a second allocation.")
            }
            guard !creating || (!before.contains { $0.feeds(bus) }
                && !offered.contains { $0.number == bus && $0.title.contains("→") }) else {
                return await leave(.staleSnapshot, "Bus \(bus) already has a feeder or a named destination.")
            }
            guard via != .output || (before[source].outputAssignment != nil
                  && currentOutputMenuAssignment(in: popup.menu, runtime: ax) == before[source].outputAssignment) else {
                return await leave(.readbackUnavailable, "The source output cannot be restored.")
            }
            extras["reused"] = !receivers.isEmpty
            extras["receivers"] = receivers.map { ["strip_index": $0, "name": before[$0].name as Any] }
            if case .refused(let error, let hint, let more) = busCheck(into: bus, from: source, strips: elements, runtime: ax, creatingAux: true) {
                return await leave(error, hint + ".", more)
            }
            guard case .item(let item, let path) = outputMenuChoice(for: .bus(bus), in: popup.menu, runtime: ax,
                requiring: via == .send ? .send : .output),
                  AXHelpers.getAttribute(item, kAXEnabledAttribute as String, runtime: ax) as Bool? == true else {
                return await leave(.elementNotFound, "The menu does not offer bus \(bus) exactly once.")
            }
            guard let baseline = auxDrawing(whole, runtime: ax, peers: drawn, allowPartialPeers: true), baseline.routes == before,
                  original.held(in: whole, runtime: ax) else {
                return await leave(.readbackUnavailable, "The ordered Mixer population is ambiguous, incomplete or changed.")
            }
            // For mix_ the journal checks both populations across the view
            // redraw. Hash ordered content, since strip handles can all expire.
            let evidence = [session.uuidString, execution.key, execution.request, project, String(CFHash(whole.window)),
                            String(source), String(bus), String(reflecting: headers.map { CFHash($0) }),
                            reference == nil ? String(reflecting: elements.map { CFHash($0) }) : "verified_mix_reference",
                            String(reflecting: before.map(\.content)), String(reflecting: tracks.sorted { $0.key < $1.key }),
                            String(reflecting: offered)]
            guard let encoded = try? JSONEncoder().encode(evidence) else {
                return await leave(.readbackUnavailable, "The approval snapshot could not be encoded.")
            }
            let digest = AuxBus.digest(encoded)
            #if FAULT_TEST_SEAM
            // Compare preview and commit without recording project paths or track names.
            if execution.claim == nil || execution.hash != digest {
                let fields = ["session", "key", "request", "project", "window", "source", "bus",
                              "headers", "strips", "routes", "tracks", "offered"]
                let parts = zip(fields, evidence).map { $0.0 + "=" + AuxBus.digest(Data($0.1.utf8)) }
                OperationTraceContext.traceMenuProbe("aux_plan_" + parts.joined(separator: ","))
            }
            #endif
            extras["will_create_aux"] = creating
            extras["source_name"] = before[source].name
            extras["source_output_before"] = before[source].outputAssignment?.json
            guard let journal = execution.journal, let claim = execution.claim else {
                let closed = await popup.close(timing: timing, runtime: ax)
                extras["menu_closed"] = closed
                guard closed, unchanged() else {
                    return refuse(.staleSnapshot, "The source menu did not close or the Mixer changed. Preview again.")
                }
                if let reference, let visible, let visibleIndex {
                    await execution.journal?.rememberAuxPreview(
                        .init(owner: reference, visible: visible, index: visibleIndex, all: original),
                        key: execution.key, session: session)
                }
                extras["confirmed_plan_hash"] = digest
                extras["outcome"] = "preview"
                extras["changed"] = false
                return .success(HonestContract.encodeStateA(extras: extras))
            }
            guard execution.hash == digest, !creating || execution.create, await journal.owns(claim) else {
                return await leave(.staleSnapshot, "Preview again and approve that exact allocation with confirmed:true and allow_create_aux:true for creation.")
            }
            guard let knobsBefore = sendKnobs(of: strip, runtime: ax)?.map(\.level) else {
                return await leave(.staleSnapshot, "The source send controls could not be verified.")
            }
            let stopped = auxStopped(in: whole.window, excluding: popup, runtime: runtime)
            guard stopped else {
                return await leave(.unsupportedState, "Stopped transport could not be verified while the slot menu was open.")
            }
            guard unchanged(stopped: stopped) else {
                return await leave(.staleSnapshot, "The project, track headers or Mixer routing could not be revalidated.")
            }
            guard alone(strip, whole.mixer) else {
                return await leave(.selectionNotExclusive, "The source selection changed before connection.",
                                   ["aux_selection_refused": true])
            }
            guard popup.isOpen(runtime: ax) else {
                return await leave(.staleSnapshot, "The original slot menu is no longer open.")
            }
            if let repair = ApprovedSessionRepair.current {
                var namespace: [Int]?
                var available: [Int]?
                let checked = currentOutputMenuAssignment(in: popup.menu, runtime: ax,
                    observingAllocationCandidates: { available = $0 }, observingBusNumbers: { namespace = $0 })
                guard creating, available?.contains(bus) == true,
                      repair.allocationHeld(elements, inserted: nil, original: true),
                      popup.isOpen(runtime: ax), alone(strip, whole.mixer),
                      checked == before[source].outputAssignment, let namespace,
                      await repair.permitsAuxCreation(bus: bus, key: execution.key, offered: namespace) else {
                    return await leave(.staleSnapshot, "The approved creation was cancelled or its source changed.")
                }
            }
            guard OperationTraceContext.admitMenuChoice() else {
                return await leave(OperationTraceContext.menuChoiceError, "Stopped before connecting the bus.")
            }
            _ = AXHelpers.performAction(item, kAXPressAction as String, runtime: ax)
            extras["write_attempted"] = true
            extras["menu_path"] = path
            extras["menu_closed"] = await popup.close(chosen: true, timing: timing, runtime: ax)

            var peers = await exposeRedrawnAuxPeers(whole, expected: before, source: source, bus: bus, inserting: creating,
                outputEdge: outputEdge, extras: &extras, runtime: runtime, timing: timing, current: { current() })

            // Two equal readings: Logic rebuilds the strips when it makes one.
            var last: [AuxBus.Strip]?
            var previous: [AuxBus.Strip]?
            var lastElements: [AXUIElement]?
            var samples = 0
            let landed = await poll(timing.landing, every: timing.poll) { () -> AuxBus.Landed? in
                samples += 1
                lastElements = whole.strips(runtime: ax)
                let now = peers.routes(lastElements, ax)
                defer { previous = last; last = now }
                guard let now, let prior = last, AuxBus.uniformRows(prior), now == prior else { return nil }
                return AuxBus.landed(before: before, now: now, source: source, via: via, bus: bus, mayCreate: receivers.isEmpty)
            }
            func unsure(_ reason: HonestContract.UncertainReason, _ hint: String) -> ChannelResult {
                // Keep the actual failed poll. For later failures show the configuration as it now reads.
                let live = landed == nil ? lastElements : whole.strips(runtime: ax)
                let routes = landed == nil && peers.valid ? last : live?.map { routing(of: $0, runtime: ax) }
                var inserted = live?.count == elements.count + 1 ? landed?.created : nil
                var replaced = Set<Int>()
                if let live {
                    if inserted == nil, live.count == elements.count + 1 {
                        let fresh = live.indices.filter { i in !elements.contains { CFEqual($0, live[i]) } }
                        if fresh.count == 1 { inserted = fresh[0] }
                    }
                    if live.count == elements.count || inserted != nil {
                        for (old, index) in live.indices.filter({ $0 != inserted }).enumerated()
                            where elements.indices.contains(old) && !CFEqual(elements[old], live[index]) {
                            replaced.insert(index)
                        }
                    }
                }
                extras["observed_changes"] = AuxBus.observedChanges(before: before, now: routes, source: source,
                    via: via, bus: bus, inserted: inserted, replaced: replaced)
                if let routes {
                    extras["observed_receivers"] = AuxBus.receivers(of: bus, in: routes).map { index -> [String: Any] in
                        ["strip_index": index, "name": routes[index].name as Any? ?? NSNull()]
                    }
                } else {
                    extras["observed_receivers"] = NSNull()
                }
                extras["strip_count_before"] = before.count
                extras["strip_count_after"] = routes?.count as Any? ?? NSNull()
                if landed == nil {
                    extras["landing_samples"] = samples
                    let stable = last != nil && last == previous
                    extras["landing_stable"] = stable
                    if !peers.valid {
                        extras["landing_failure"] = "source_or_peer_mismatch"
                    } else if let last {
                        if !stable { extras["landing_failure"] = "no_two_equal_reads" }
                        else if last.count != before.count + (creating ? 1 : 0) { extras["landing_failure"] = "strip_count" }
                        else if creating && AuxBus.receivers(of: bus, in: last).count != 1 {
                            extras["landing_failure"] = "receiver_input"
                        } else { extras["landing_failure"] = "source_or_peer_mismatch" }
                    } else { extras["landing_failure"] = "strip_enumeration" }
                    if let previous, previous != last {
                        extras["previous_changes"] = AuxBus.observedChanges(before: before, now: previous,
                            source: source, via: via, bus: bus)
                    }
                }
                extras["hint"] = hint
                extras["safe_to_retry"] = false
                extras["outcome"] = extras["created_aux"] == nil ? "outcome_unknown" : "configuration_partial"
                return .success(HonestContract.encodeStateB(reason: reason, extras: extras))
            }
            let currentTracks = AXLogicProElements.trackNames(runtime: runtime)
            extras["added_tracks"] = currentTracks?.keys.sorted().filter { tracks[$0] == nil }.map {
                ["index": $0, "name": currentTracks?[$0] as Any]
            }
            guard let landed, landed.created != nil || !receivers.isEmpty, let after = last else {
                return unsure(.readbackMismatch, "Bus \(bus) was chosen, but the Mixer does not show just that change. Look at it before the next write; nothing was put back.")
            }
            extras["changed"] = true
            extras["source_strip_index"] = landed.source
            guard var drawing = auxDrawing(whole, runtime: ax, peers: peers, allowPartialPeers: true), drawing.routes == after,
                  after[landed.source].complete, landed.created.map({ after[$0].complete }) ?? true,
                  drawing.follows(original, inserted: landed.created), let connected = whole.rebound() else {
                return unsure(.readbackMismatch, "The landed Mixer population is ambiguous, incomplete or only partly replaced.")
            }
            if let repair = ApprovedSessionRepair.current,
               !repair.allocationHeld(drawing.elements, inserted: landed.created, original: false, peers: peers) {
                return unsure(.readbackMismatch, "Protected Mixer settings changed during allocation.")
            }
            if via == .send {
                extras["send_ordinal"] = after[landed.source].occupiedSends.first { $0.destinationDisplay.flatMap(AuxBus.sendNumber) == bus }?.ordinal
            }
            var face = landed.created.flatMap { auxFace(of: drawing.elements[$0], runtime: runtime) }
            if let index = landed.created {
                extras["created_aux"] = ["strip_index": index, "name": after[index].name as Any, "bus": bus,
                                         "output": after[index].outputAssignment?.json as Any]
                extras["initial_aux"] = extras["created_aux"]
                extras["initial_controls"] = face?.controls
                if let face {
                    var settings: [String: Any] = [:]
                    settings["format"] = face.format
                    settings["volume_raw"] = face.volumeRaw
                    settings["pan_raw"] = face.panRaw
                    extras["initial_settings"] = settings
                    if !face.unreadSettings.isEmpty {
                        extras["initial_settings_unread"] = face.unreadSettings
                        extras["initial_settings_reason"] = "No unique control with a readable typed value"
                    }
                    if face.routing.outputAssignment == nil {
                        extras["initial_output_unread"] = "No typed output assignment"
                    }
                }
            }
            guard currentTracks == tracks, await journal.owns(claim), current(),
                  drawing.held(in: connected, runtime: ax),
                  !creating || (face != nil && face?.routing.occupiedSends.isEmpty == true
                      && (face?.hasDirectOutput == true || (!requireInitialSettings && face?.routing.outputAssignment == nil))
                      && (!requireInitialSettings || face?.unreadSettings.isEmpty == true)
                      && face?.routing == landed.created.map({ after[$0] })) else {
                return unsure(.readbackUnavailable, "Inspect the source, Aux and Arrange tracks. No further configuration or deletion is authorized.")
            }
            let linked = drawing.elements[landed.source]
            guard let connection = auxConnectionSlot(via, bus: bus, strip: linked, route: after[landed.source], runtime: ax),
                  let check = await MixerPopup.open(connection, in: [connected.mixer], timing: timing, runtime: ax) else {
                return unsure(.readbackUnavailable, "The source menu could not be reopened. Inspect the connection.")
            }
            let checks = auxConnectionChecks(via, bus: bus, menu: check.menu, runtime: ax)
            guard await check.close(timing: timing, runtime: ax), let checks, current(),
                  drawing.held(in: whole, runtime: ax), peers.routingIn(whole, ax) == after else {
                return unsure(.readbackMismatch, "The checked source destination did not confirm the connection.")
            }
            extras["checked_bus"] = bus
            var missed: [String] = []
            var expectedSource = after[landed.source]
            if let level, via == .send {
                if await journal.owns(claim), current(), drawing.held(in: whole, runtime: ax),
                   let knob = newSendKnob(in: linked, before: knobsBefore, runtime: ax),
                   let peers = sendKnobs(of: linked, runtime: ax)?.filter({ !CFEqual($0.knob, knob) }) {
                    // Keep the same physical knob even when the two levels
                    // coincide. Re-solving a cluster mid-move is ambiguous.
                    let children = AXHelpers.getChildren(linked, runtime: ax)
                    let position = children.firstIndex { CFEqual($0, knob) }
                    let peerPositions = peers.compactMap { peer in children.firstIndex { CFEqual($0, peer.knob) } }
                    var stop: String?
                    var moves = 0
                    func knobHeld() -> Bool {
                        guard OperationTraceContext.canPrepareMenu else { stop = OperationTraceContext.menuChoiceError.rawValue; return false }
                        do { try SessionPopulationObservation.requireOwnedAcquisition() }
                        catch { stop = "session_" + String(describing: error); return false }
                        guard alone(linked, connected.mixer), let position, let parent: AXUIElement = AXHelpers.getAttribute(knob, kAXParentAttribute as String, runtime: ax),
                              CFEqual(parent, linked) else { stop = "knob_detached"; return false }
                        let live = AXHelpers.getChildren(linked, runtime: ax)
                        guard live.indices.contains(position), CFEqual(live[position], knob)
                        else { stop = "knob_replaced_or_moved"; return false }
                        guard peerPositions.count == peers.count,
                              zip(peerPositions, peers).allSatisfy({ live.indices.contains($0) && CFEqual(live[$0], $1.knob) }),
                              peers.map({ AXValueExtractors.extractSliderValue($0.knob, runtime: ax) }) == knobsBefore
                        else { stop = "peer_knob_changed"; return false }
                        return true
                    }
                    let result = stepSlider(knob, runtime: ax, isCurrent: knobHeld, sendTarget: level,
                                            onStop: { stop = stop ?? $0 }, willMove: { moves += 1 },
                                            distance: { levelDistance(from: $0.text, to: level) })
                    let held = await journal.owns(claim) && current() && drawing.held(in: whole, runtime: ax)
                    guard case .reached(let reading) = result, held, knobHeld(),
                          sendKnobs(of: linked, runtime: ax)?.filter({ !CFEqual($0.knob, knob) }).map(\.level) == knobsBefore,
                          AXValueExtractors.extractSliderValue(knob, runtime: ax) == reading.raw,
                          AXValueExtractors.extractValueDescription(knob, runtime: ax) == reading.text else {
                        extras["not_done"] = ["level_db"]
                        extras["level_stop"] = stop ?? (!held ? "ownership_after_steps" :
                            (result.neighbours == nil ? "level_readback" : "between_steps"))
                        extras["level_moves"] = moves
                        extras["level_last_raw"] = AXValueExtractors.extractSliderValue(knob, runtime: ax)
                        extras["level_last_text"] = AXValueExtractors.extractValueDescription(knob, runtime: ax)
                        extras["neighbouring_levels"] = result.neighbours
                        let steps = result.neighbours.map { " Observed " + $0.joined(separator: " and ") + " dB." } ?? ""
                        return unsure(.readbackMismatch, "The new send did not hold at " + levelText(level) + " dB." + steps)
                    }
                    let updated = routing(of: linked, runtime: ax)
                    guard updated.sameOutside(.send, expectedSource),
                          let index = updated.occupiedSends.firstIndex(where: { $0.destinationDisplay.flatMap(AuxBus.sendNumber) == bus })
                    else { return unsure(.readbackMismatch, "The source changed during the level adjustment.") }
                    var adjusted = updated.content
                    let prior = expectedSource.content
                    guard adjusted.groups.count == prior.groups.count else {
                        return unsure(.readbackMismatch, "The number of occupied sends changed.")
                    }
                    let clustered = adjusted.clusters.contains { $0.ordinals.contains(index) }
                    guard knobHeld(), AXValueExtractors.extractSliderValue(knob, runtime: ax) == reading.raw,
                          AXValueExtractors.extractValueDescription(knob, runtime: ax) == reading.text,
                          clustered || (adjusted.groups[index].levelRaw == reading.raw && adjusted.groups[index].levelDescription == reading.text) else {
                        extras["not_done"] = ["level_db"]
                        extras["level_stop"] = stop ?? "strip_readback"
                        return unsure(.readbackMismatch, "The new send level changed on the strip readback.")
                    }
                    adjusted.groups[index].levelRaw = prior.groups[index].levelRaw
                    adjusted.groups[index].levelDescription = prior.groups[index].levelDescription
                    guard adjusted.groups == prior.groups, adjusted.clusters.map(\.ordinals) == prior.clusters.map(\.ordinals) else {
                        return unsure(.readbackMismatch, "A send changed outside the approved level adjustment.")
                    }
                    expectedSource = updated
                    extras["send_level_db"] = reading.text.flatMap(Self.level).map(levelText) ?? NSNull()
                } else { extras["level_stop"] = "knob_unproved"; missed.append("level_db") }
            }

            // Advance the baseline only across the one write just made. In particular a
            // rename cannot silently approve an output change intended for the next step.
            func refresh(name: String? = nil, output: OutputAssignment? = nil) -> Bool {
                guard current(), let next = auxDrawing(whole, runtime: ax, peers: peers, allowPartialPeers: true),
                      next.routes.count == drawing.routes.count,
                      next.routes[landed.source] == expectedSource,
                      AuxBus.landed(before: before, now: next.routes, source: source, via: via, bus: bus, mayCreate: creating) == landed,
                      next.routes.indices.allSatisfy({ $0 == landed.source || $0 == landed.created || next.routes[$0].matchesPeer(drawing.routes[$0]) })
                else { return false }
                if let index = landed.created {
                    guard next.retainsReceiver(drawing, at: index),
                          let old = face, let live = auxFace(of: next.elements[index], runtime: runtime),
                          live.routing == next.routes[index], old.controls == live.controls,
                          old.matchesSettings(live, strict: requireInitialSettings, extras: &extras),
                          live.routing.input == old.routing.input, live.routing.sameSends(as: old.routing),
                          live.routing.name == old.routing.name || (name != nil && live.routing.name == name),
                          live.routing.output == old.routing.output || (output != nil && live.routing.outputAssignment == output)
                    else { return false }
                    face = live
                }
                let changed = next.routes != drawing.routes && (name != nil || output != nil)
                if changed {
                    guard next.follows(drawing) else { return false }
                } else {
                    guard next.elements.elementsEqual(drawing.elements, by: { CFEqual($0, $1) }) else { return false }
                }
                guard next.held(in: whole, runtime: ax), current() else { return false }
                drawing = next
                return true
            }
            if let created = landed.created {
                guard await journal.owns(claim), refresh() else {
                    if let level, via == .send, let live = whole.strips(runtime: ax), live.indices.contains(landed.source),
                       let send = routing(of: live[landed.source], runtime: ax).occupiedSends.first(where: {
                           $0.destinationDisplay.flatMap(AuxBus.sendNumber) == bus
                       }), let text = send.levelDescription, levelDistance(from: text, to: level) != 0 {
                        extras["not_done"] = ["level_db"]
                        extras["send_level_db"] = send.levelDB
                        return unsure(.readbackMismatch, "The new send reads " + text + " after targeting " + levelText(level) + " dB.")
                    }
                    return unsure(.readbackMismatch, "The connection or Aux changed before configuration.")
                }
                if let wantedName {
                    guard let active = whole.rebound() else { return unsure(.readbackUnavailable, "The Mixer disappeared.") }
                    if let failure = await renameStrip(
                        drawing.elements[created], at: created, to: wantedName, in: active, timing: timing,
                        beforePopups: beforePopups, runtime: runtime, isCurrent: { OperationTraceContext.canPrepareMenu && current() && drawing.held(in: whole, runtime: ax) && alone(drawing.elements[landed.source], active.mixer) }
                    ) {
                        missed += ["name", failure.rawValue]
                        extras["not_done"] = missed
                    }
                    // AXConfirm can redraw the Mixer. Reprove the complete drawing
                    // here instead of requiring the pre-confirmation elements to live.
                    peers = await exposeRedrawnAuxPeers(whole, expected: after, source: landed.source, bus: bus,
                        outputEdge: outputEdge, extras: &extras, runtime: runtime, timing: timing, current: { current() })
                    guard await journal.owns(claim), refresh(name: wantedName) else {
                        return unsure(.readbackMismatch, "The Mixer changed outside the approved rename.")
                    }
                }
                if let token = params["output"], let output = OutputAssignment(token: token) {
                    guard let active = whole.rebound(), let live = face else {
                        return unsure(.readbackUnavailable, "The Aux disappeared before output configuration.")
                    }
                    let aux = drawing.elements[created]
                    if !(await chooseOutput(output, of: aux, at: created, in: active, timing: timing, runtime: ax,
                                           isCurrent: { current() && drawing.held(in: whole, runtime: ax) && alone(drawing.elements[landed.source], active.mixer)
                                               && auxFace(of: aux, runtime: runtime).map({ now in
                                                   now.routing == live.routing && now.controls == live.controls
                                                       && live.matchesSettings(now, strict: requireInitialSettings, extras: &extras)
                                               }) == true })) {
                        missed.append("output")
                        extras["not_done"] = missed
                        if !OperationTraceContext.canPrepareMenu {
                            return unsure(.readbackUnavailable, "The Aux was created. Its output was not verified.")
                        }
                    }
                    peers = await exposeRedrawnAuxPeers(whole, expected: after, source: landed.source, bus: bus,
                        outputEdge: outputEdge, extras: &extras, runtime: runtime, timing: timing, current: { current() })
                    guard await journal.owns(claim), refresh(output: output) else {
                        return unsure(.readbackMismatch, "The Mixer changed outside the approved output assignment.")
                    }
                }
            }
            // The initial menu may belong to a retired drawing after configuration.
            if creating && (wantedName != nil || params["output"] != nil) {
                guard let active = whole.rebound(), drawing.held(in: active, runtime: ax),
                      let slot = auxConnectionSlot(via, bus: bus, strip: drawing.elements[landed.source],
                                                   route: expectedSource, runtime: ax),
                      let menu = await MixerPopup.open(slot, in: [active.mixer], timing: timing, runtime: ax) else {
                    return unsure(.readbackUnavailable, "The final source menu could not be reopened.")
                }
                let checked = auxConnectionChecks(via, bus: bus, menu: menu.menu, runtime: ax)
                guard await menu.close(timing: timing, runtime: ax), checked == checks else {
                    return unsure(.readbackMismatch, "The source checkmarks changed during configuration.")
                }
            }
            guard await journal.owns(claim), refresh() else {
                return unsure(.readbackUnavailable, "The final connection and Aux could not be verified.")
            }
            let final = drawing.routes
            var unverified = AuxBus.unverified(before)
            AuxBus.includeUnverified(AuxBus.unverified(final), in: &unverified)
            AuxBus.reportUnverified(unverified, into: &extras)
            ApprovedSessionRepair.current?.recordUnverifiedMixer(final)
            if via == .send {
                extras["send_ordinal"] = final[landed.source].occupiedSends.first {
                    $0.destinationDisplay.flatMap(AuxBus.sendNumber) == bus
                }?.ordinal
            }
            if let face {
                if let wantedName, face.routing.name != wantedName, !missed.contains("name") {
                    missed += ["name", StripRenameFailure.notReadBack.rawValue]
                }
                if let token = params["output"], face.routing.outputAssignment?.token != token, !missed.contains("output") {
                    missed.append("output")
                }
            }
            let receipt = AuxBus.Receipt(id: execution.key, document: project, window: whole.window, tracks: tracks,
                                         bus: bus, via: via, sourceChecks: checks, session: session, headers: headers,
                                         drawing: drawing, sourceIndex: landed.source, auxIndex: landed.created,
                                         original: before[source], created: face)
            guard await journal.attachAux(receipt, to: claim) else {
                return unsure(.readbackUnavailable, "The session ended or was cancelled. Inspect the connection and Aux.")
            }
            extras["outcome"] = creating ? "created" : "reused"
            extras["receipt"] = receipt.id
            extras["inverse"] = ["tool": "logic_mixer", "command": "remove_aux_bus_verified", "params": ["receipt": receipt.id, "confirmed": true] as [String: Any]]
            extras["created_aux"] = landed.created.map { index -> Any in
                ["strip_index": index, "name": final[index].name as Any, "bus": bus, "output": final[index].outputAssignment?.json as Any]
            } ?? NSNull()
            guard missed.isEmpty else {
                extras["not_done"] = missed
                return unsure(.readbackMismatch, "The connection stands, but this did not take: " + missed.joined(separator: ", ") + ".")
            }
            return .success(HonestContract.encodeStateA(extras: extras))
            }
        }
    }

    /// The send knobs of a strip in the order it shows them, with their raw levels.
    private static func sendKnobs(of strip: AXUIElement, runtime: AXHelpers.Runtime) -> [(knob: AXUIElement, level: Double?)]? {
        guard case .success(let children) = AXHelpers.childrenResult(strip, runtime: runtime),
              let slots = AXLogicProElements.StripSlots(children, runtime: runtime) else { return nil }
        return children.filter {
            AXHelpers.getRole($0, runtime: runtime) == kAXSliderRole as String
                && slots.kind($0, runtime: runtime) == .sendLevel
        }.map { ($0, AXValueExtractors.extractSliderValue($0, runtime: runtime)) }
    }

    /// The knob a new send brought. With several sends Logic shows the knobs apart from the sends, so it is the one
    /// whose removal leaves the levels of before. Nil when two places fit: two silent sends beside each other.
    private static func newSendKnob(in strip: AXUIElement, before: [Double?], runtime: AXHelpers.Runtime) -> AXUIElement? {
        guard let now = sendKnobs(of: strip, runtime: runtime) else { return nil }
        guard !before.contains(where: { $0 == nil }), now.count == before.count + 1 else { return nil }
        let fits = now.indices.filter { index in
            var rest = now.map(\.level)
            rest.remove(at: index)
            return rest == before
        }
        return fits.count == 1 ? now[fits[0]].knob : nil
    }

    /// One strip's output through its own slot menu, read again from the strip.
    private static func chooseOutput(_ output: OutputAssignment, of strip: AXUIElement, at index: Int, in whole: WholeMixer,
                                     timing: MixerPopupTiming, runtime: AXHelpers.Runtime, isCurrent: () -> Bool) async -> Bool {
        func reads() -> Bool {
            guard let strips = whole.strips(runtime: runtime), strips.indices.contains(index) else { return false }
            return routing(of: strips[index], runtime: runtime).outputAssignment == output
        }
        if reads() { return true }
        if case .bus(let bus) = output {
            guard let strips = whole.strips(runtime: runtime),
                  case .receivers = busCheck(into: bus, from: index, strips: strips, runtime: runtime) else { return false }
        }
        guard let slot = AXLogicProElements.outputSlotButton(in: strip, runtime: runtime),
              let popup = await MixerPopup.open(slot, in: [whole.mixer], timing: timing, runtime: runtime) else { return false }
        guard case .item(let item, _) = outputMenuChoice(for: output, in: popup.menu, runtime: runtime, requiring: .output),
              let strips = whole.strips(runtime: runtime), strips.indices.contains(index),
              CFEqual(strip, strips[index]), isCurrent(), OperationTraceContext.admitMenuChoice() else {
            _ = await popup.close(timing: timing, runtime: runtime)
            return false
        }
        _ = AXHelpers.performAction(item, kAXPressAction as String, runtime: runtime)
        _ = await popup.close(chosen: true, timing: timing, runtime: runtime)
        return await poll(timing.landing, every: timing.poll) { reads() ? true : nil } == true
    }
}

extension AuxBus {
    static func restored(_ fields: [String: Any]) -> Bool {
        fields["mixer_view_restored"] as? Bool == true && fields["selection_restored"] as? Bool == true
            && fields["region_selection_before_unreadable"] as? Bool != true
            && fields["region_selection_restored"] as? Bool != false
    }

    static func creationHash(_ result: ChannelResult, bus: Int, before: OutputAssignment) -> String? {
        guard result.isSuccess, let fields = SagaWire.jsonObject(result.message) as? [String: Any],
              restored(fields), fields["write_attempted"] as? Bool == false,
              fields["state"] as? String == "A", fields["outcome"] as? String == "preview",
              fields["will_create_aux"] as? Bool == true, fields["reused"] as? Bool == false,
              fields["menu_closed"] as? Bool == true, fields["bus"] as? Int == bus,
              fields["via"] as? String == "output",
              let prior = fields["source_output_before"] as? NSDictionary, prior.isEqual(to: before.json),
              let hash = fields["confirmed_plan_hash"] as? String, hash.utf8.count == 64 else { return nil }
        return hash
    }
}

extension AccessibilityChannel {
    /// Reread the whole ordered population and the source menu after the
    /// lifecycle adapter has returned and restored the original view.
    static func verifyAuxOutput(_ receipt: AuxBus.Receipt, removed: Bool, repair: ApprovedSessionRepair? = nil,
                                runtime: AXLogicProElements.Runtime) async -> Bool {
        guard let aux = receipt.auxIndex, let face = receipt.created,
              face.routing.inputBus == receipt.bus, face.routing.occupiedSends.isEmpty,
              let before = receipt.outputBefore, auxStopped(runtime) else { return false }
        guard face.hasDirectOutput, face.unreadSettings.isEmpty else { return false }
        let ax = runtime.ax
        let reading = await WholeMixer.withView(runtime: runtime, timing: .live,
            refusing: { hint, _ in .error(hint) }, body: { whole in
                var expected = receipt.drawing.routes
                var index = receipt.sourceIndex
                if removed {
                    expected[index] = receipt.original
                    expected.remove(at: aux)
                    if index > aux { index -= 1 }
                }
                func current() -> Bool {
                    (try? SessionPopulationObservation.requireOwnedAcquisition()) != nil
                        && CFEqual(whole.window, receipt.window)
                        && document(of: whole.window, runtime: runtime) == receipt.document
                        && AXLogicProElements.trackNames(runtime: runtime) == receipt.tracks
                        && AXLogicProElements.allTrackHeaders(runtime: runtime).elementsEqual(receipt.headers, by: { CFEqual($0, $1) })
                        && auxStopped(runtime)
                }
                var diagnostics: [String: Any] = [:]
                let peers = await exposeRedrawnAuxPeers(whole, expected: expected, source: index, bus: receipt.bus,
                    extras: &diagnostics, runtime: runtime, timing: .live, current: current)
                if let unread = diagnostics["unread_peers"] as? [Int] { repair?.recordUnreadPeers(unread) }
                guard current(), let drawing = auxDrawing(whole, runtime: ax, peers: peers, allowPartialPeers: !removed),
                      repair?.allocationHeld(drawing.elements, inserted: removed ? nil : aux, original: false, peers: peers) != false,
                      drawing.routes == expected, drawing.follows(receipt.drawing, deleted: removed ? aux : nil),
                      removed || drawing.retainsReceiver(receipt.drawing, at: aux),
                      removed || auxFace(of: drawing.elements[aux], runtime: runtime) == face,
                      let slot = AXLogicProElements.outputSlotButton(in: drawing.elements[index], runtime: ax),
                      let popup = await MixerPopup.open(slot, in: [whole.mixer], timing: .live, runtime: ax)
                else { return .error("Aux population changed") }
                let assignment = currentOutputMenuAssignment(in: popup.menu, runtime: ax)
                guard await popup.close(timing: .live, runtime: ax),
                      assignment == (removed ? before : .bus(receipt.bus)), current(),
                      drawing.held(in: whole, runtime: ax), peers.routingIn(whole, ax) == expected,
                      removed || auxFace(of: drawing.elements[aux], runtime: runtime) == face
                else { return .error("Aux routing changed") }
                guard repair?.allocationHeld(drawing.elements, inserted: removed ? nil : aux, original: false, peers: peers) != false
                else { return .error("Protected Mixer controls changed") }
                if let bus = repair?.allocationSendBus {
                    guard let slot = auxConnectionSlot(.send, bus: bus, strip: drawing.elements[index],
                              route: expected[index], runtime: ax),
                          let send = await MixerPopup.open(slot, in: [whole.mixer], timing: .live, runtime: ax)
                    else { return .error("Send unavailable") }
                    let checks = auxConnectionChecks(.send, bus: bus, menu: send.menu, runtime: ax)
                    guard await send.close(timing: .live, runtime: ax), AXLocalePolicy.isOnlyPostFader(checks),
                          current(), drawing.held(in: whole, runtime: ax), peers.routingIn(whole, ax) == expected,
                          repair?.allocationHeld(drawing.elements, inserted: removed ? nil : aux, original: false, peers: peers) == true
                    else { return .error("Send changed") }
                }
                return .success(HonestContract.encodeStateA(extras: ["verified_output": true]))
            })
        guard reading.isSuccess, let fields = SagaWire.jsonObject(reading.message) as? [String: Any] else { return false }
        return AuxBus.restored(fields) && fields["verified_output"] as? Bool == true
    }
}
