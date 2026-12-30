@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

// #1588 Chord Track. Shapes and strings are the ones measured on Logic, ko and en,
// 2026-12-15: the lane is an AXLayoutArea "코드 트랙", a group's description is `코드 그룹 <name>` and its
// help starts with the start bar, the Create Chord button only answers a real click, the editor's
// root/bass buttons open an 18-item AXMenu on AXPress, the type/extension toggles only answer clicks,
// and Escape closes the editor.

private func decode(_ s: String) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] ?? [:]
}

private let notes = AccessibilityChannel.chordNoteSpellings

private final class ChordFake: @unchecked Sendable {
    let b = FakeAXRuntimeBuilder()
    let app, window, menuBar, chordItem, lane, create: AXUIElement
    private let lock = NSLock()
    private var nextID = 50_000
    var clicks: [CGPoint] = []
    var keys: [CGKeyCode] = []
    var presses: [String] = []
    var shown: Bool
    var groups: [AXUIElement] = []
    var popover: AXUIElement?
    var menu: AXUIElement?
    var toggles: [AXUIElement] = []
    // Chord state of the group being edited.
    var root = 0, quality = "major", exts: [String] = [], bass: Int?
    var editing: AXUIElement?
    var createWorks = true
    var position = "2.3.1.1"
    var moves: [String] = []
    enum Fault: CaseIterable {
        case reveal, header, enumeration, role, unverifiedMove, wrongPosition, hit, staleFrame, restore, dismissal, menu, hide
    }
    var fault: Fault?
    /// Presses on the Chord Track menu item take, and are answered as failed.
    var menuAnswersFailed = false
    var notePressAnswered = true
    var noteFault: String?
    var rootButton: AXUIElement?
    var dTitle = "D"
    var loseSecondHit = false
    var replaceEditor = false
    var wide = false
    var wrongField = false
    var slashField: String?
    var wrongAnchor = false
    var foreignPopoverWindow = false
    var unreadableAfterEscape = false
    var transportStarted = false
    var startAfterFirstReading = false
    var positionReads = 0
    var cancelOnMove = false
    var cleanupDeliveryFailed = false
    var changeProjectOnReveal = false
    var noLaneValue = false
    var compactDisplay = false
    var displayFault: String?
    var displayRestores = 0
    var unreadableCell: AXUIElement?
    var editorHasLeafTextField = false
    var finalFault: String?
    var dismissedReads = 0
    var menuReads = 0
    var itemPresses = 0
    /// Presses on the menu item that only refresh it, because it was still disabled.
    var idlePresses = 0
    /// Logic scrolls to the playhead when it moves.
    var whenPlayheadMoves: (() -> Void)?
    /// All chords lie in one group, as when one is made within the length of another.
    var oneGroup = false
    /// How far the first chord inside the group is from where Logic says it is, as after a scroll (LB-161).
    var innerPlaceIsOffBy: CGFloat = 0
    private lazy var wholeGroup = b.element(90_100)
    private lazy var container = b.element(90_101)

    /// As Logic 13.0 shows it: the group names all chords, its help gives their places, and only the first
    /// chord is an element of its own (LB-151). Each chord reaches to the next one, the last to bar 6.
    private func layoutOneGroup() {
        for (element, role) in [(wholeGroup, kAXLayoutItemRole), (container, kAXLayoutAreaRole)] {
            b.setAttribute(element, kAXRoleAttribute as String, role as String)
        }
        let edges = groups.map { place(of: $0) } + [580]
        for (index, chord) in groups.enumerated() {
            b.setAttribute(chord, kAXSizeAttribute as String, axSize(edges[index + 1] - edges[index], 24))
        }
        for element in [wholeGroup, container] {
            b.setAttribute(element, kAXPositionAttribute as String, axPoint(edges[0], 200))
            b.setAttribute(element, kAXSizeAttribute as String, axSize(580 - edges[0], 24))
        }
        let all = groups.map { b.attributeValue($0, kAXDescriptionAttribute as String) as? String ?? "" }
        let names = all.map { $0.components(separatedBy: " 5 마디")[0] }
        b.setAttribute(wholeGroup, kAXDescriptionAttribute as String, "코드 그룹 " + names.joined(separator: ", "))
        b.setAttribute(wholeGroup, kAXHelpAttribute as String,
                       "코드 그룹은 5 마디 에서 시작하여 6 마디 , \(all.joined(separator: ", "))에서 끝납니다. 코드. ")
        let inner = b.element(90_102)
        b.setAttribute(inner, kAXRoleAttribute as String, kAXLayoutItemRole as String)
        b.setAttribute(inner, kAXDescriptionAttribute as String, all[0])
        b.setAttribute(inner, kAXPositionAttribute as String, axPoint(edges[0] + innerPlaceIsOffBy, 200))
        b.setAttribute(inner, kAXSizeAttribute as String, axSize(edges[1] - edges[0], 24))
        b.setChildren(container, [inner])
        b.setChildren(wholeGroup, [container])
        b.setChildren(lane, [wholeGroup])
    }

    private func place(of chord: AXUIElement) -> CGFloat {
        var at = CGPoint.zero
        if let place = b.attributeValue(chord, kAXPositionAttribute as String) { AXValueGetValue(place as! AXValue, .cgPoint, &at) }
        return at.x
    }

    /// Everything that went out, in order: mouse events, keys and started scripts.
    var timeline: [String] = []
    var asking = InputGuard(pointRefusal: { _ in nil }, keyRefusal: { nil })

    /// `mouse()` with each event in the timeline, behind the check.
    func guardedMouse() -> AXMouseHelper.Runtime {
        let base = mouse()
        return AXMouseHelper.Runtime(
            postMouseEvent: { [self] type, point, count in
                timeline.append(type == .leftMouseDown ? "down" : type == .leftMouseUp ? "up" : "move")
                return base.postMouseEvent(type, point, count)
            },
            postKeyEvent: { [self] key in timeline.append("key\(key)"); return base.postKeyEvent(key) },
            postUnicodeScalar: { [self] scalar in timeline.append("text"); return base.postUnicodeScalar(scalar) },
            sleepMicros: base.sleepMicros
        ).guarded(by: asking)
    }

    func drive() -> AccessibilityChannel.ChordDrive {
        .init(position: { [self] in
            positionReads += 1
            if displayFault == "slow", !compactDisplay, positionReads == 2 {
                Thread.sleep(forTimeInterval: ControlBarDisplayMode.positionComponentsTimeout + 0.05)
                return nil
            }
            if Task.isCancelled || (startAfterFirstReading && positionReads > 1) { return nil }
            return self.compactDisplay || (self.transportStarted && !self.keys.isEmpty) ? nil : self.position }, move: { [self] next in
            // The real move is a script that types: one input of the call, started only past the real check.
            if let cause = ScriptedKeys.refusalBeforeStart(
                "key code 36", guarded: asking, activate: { true }, sleepMicros: { _ in }) {
                return ScriptedKeys.refused(sent: 0, cause: cause).isSuccess
            }
            InputCutOff.sent(true)
            timeline.append("script")
            moves.append(next)
            whenPlayheadMoves?()
            if fault == .restore && moves.count > 1 { return false }
            position = fault == .wrongPosition && moves.count == 1 ? "8.1.1.1" : next
            if cancelOnMove && moves.count == 1 { withUnsafeCurrentTask { $0?.cancel() } }
            if cleanupDeliveryFailed && moves.count > 1 { return false }
            return fault != .unverifiedMove
        }, frontmost: { true }, hit: { [self] _, _ in
            fault != .hit && !(loseSecondHit && groupUps.count == 1)
        }, selectFullDisplay: { [self] in
            let lease = ControlBarDisplayMode.Lease(original: "compact", window: window,
                windowTitle: nil, document: "fixture", popup: create)
            compactDisplay = displayFault == "partial"
            if displayFault == "unsettled" { return .unsettled(lease, "timeout") }
            return .switched(lease)
        }, restoreDisplay: { [self] _ in
            displayRestores += 1
            if displayFault == "restore" { return .refused("changed") }
            compactDisplay = true
            return .restored
        })
    }

    init(shown: Bool = false, existingAt bars: [Int] = []) {
        self.shown = shown
        app = b.element(1); window = b.element(2); menuBar = b.element(3)
        lane = b.element(4); create = b.element(5); chordItem = b.element(6)
        b.setAttribute(app, kAXWindowsAttribute as String, [window] as CFArray)
        b.setAttribute(app, kAXMenuBarAttribute as String, menuBar)
        b.setAttribute(window, kAXRoleAttribute as String, kAXWindowRole as String)
        b.setAttribute(window, kAXTitleAttribute as String, "fx - 트랙")
        let trackMenu = b.element(10), trackSub = b.element(11), global = b.element(12), globalSub = b.element(13)
        b.setAttribute(trackMenu, kAXTitleAttribute as String, "트랙")
        b.setAttribute(global, kAXTitleAttribute as String, "글로벌 트랙")
        b.setAttribute(chordItem, kAXTitleAttribute as String, "코드 트랙")
        b.setAttribute(chordItem, kAXRoleAttribute as String, kAXMenuItemRole as String)
        b.setChildren(menuBar, [trackMenu]); b.setChildren(trackMenu, [trackSub]); b.setChildren(trackSub, [global])
        b.setChildren(global, [globalSub]); b.setChildren(globalSub, [chordItem])
        b.setAttribute(lane, kAXRoleAttribute as String, kAXLayoutAreaRole as String)
        b.setAttribute(lane, kAXPositionAttribute as String, axPoint(-1152, 198))
        b.setAttribute(lane, kAXSizeAttribute as String, axSize(9000, 26))
        b.setAttribute(lane, kAXDescriptionAttribute as String, "코드 트랙")
        b.setAttribute(create, kAXRoleAttribute as String, kAXButtonRole as String)
        b.setAttribute(create, kAXDescriptionAttribute as String, "코드 생성")
        b.setAttribute(create, kAXPositionAttribute as String, axPoint(540, 200))
        b.setAttribute(create, kAXSizeAttribute as String, axSize(20, 20))
        for bar in bars { groups.append(group(bar: bar, name: "c major")) }
        relayout()
    }

    func id() -> Int { lock.withLock { nextID += 1; return nextID } }

    func group(bar: Int, beat: Int = 1, name: String) -> AXUIElement {
        let g = b.element(id())
        b.setAttribute(g, kAXRoleAttribute as String, kAXLayoutItemRole as String)
        b.setAttribute(g, kAXDescriptionAttribute as String,
                       oneGroup ? "\(name) \(bar) 마디 \(beat == 1 ? "" : "\(beat) 비트 ")" : "코드 그룹 \(name)")
        b.setAttribute(g, kAXHelpAttribute as String, "코드 그룹은 \(bar) 마디 \(beat == 1 ? "" : "\(beat) 비트 ")에서 시작하여 \(bar + 1) 마디 , \(name) \(bar) 마디 에서 끝납니다. ")
        b.setAttribute(g, kAXPositionAttribute as String, axPoint(CGFloat(bar) * 100 + CGFloat(beat - 1) * 20, 200))
        b.setAttribute(g, kAXSizeAttribute as String, axSize(40, 24))
        return g
    }

    var name: String {
        var n = AccessibilityChannel.chordReadbackNote(root) + " " + quality
        for e in exts { n += " " + e }
        if let bass { n += "/" + AccessibilityChannel.chordReadbackNote(bass) }
        return n
    }

    func relayout() {
        b.setAttribute(chordItem, "AXMenuItemMarkChar", shown ? "✓" : "")
        if oneGroup, !groups.isEmpty { layoutOneGroup() } else { b.setChildren(lane, groups) }
        var kids: [AXUIElement] = shown ? [create, lane] : []
        if let popover, foreignPopoverWindow {
            let other = b.element(90001)
            b.setAttribute(other, kAXRoleAttribute as String, kAXWindowRole as String)
            b.setChildren(other, [popover])
            b.setAttribute(app, kAXWindowsAttribute as String, [window, other] as CFArray)
        } else if let popover { kids.append(popover) }
        if let menu { kids.append(menu) }
        b.setChildren(window, kids)
        if let editing {
            let old = b.attributeValue(editing, kAXDescriptionAttribute as String) as? String ?? ""
            b.setAttribute(editing, kAXDescriptionAttribute as String,
                           oneGroup ? name + (old.range(of: " 5 마디").map { String(old[$0.lowerBound...]) } ?? "") : "코드 그룹 \(name)")
            if oneGroup, !groups.isEmpty { layoutOneGroup() }
        }
    }

    func openEditor(for g: AXUIElement) {
        editing = g
        let pop = b.element(id()), content = b.element(id())
        b.setAttribute(pop, kAXRoleAttribute as String, "AXPopover")
        if wide {
            b.setAttribute(g, kAXPositionAttribute, axPoint(580, 199))
            b.setAttribute(g, kAXSizeAttribute, axSize(862, 24))
        }
        var at = CGPoint.zero, size = CGSize(width: 40, height: 24)
        if let place = b.attributeValue(g, kAXPositionAttribute as String) { AXValueGetValue(place as! AXValue, .cgPoint, &at) }
        if let own = b.attributeValue(g, kAXSizeAttribute as String) { AXValueGetValue(own as! AXValue, .cgSize, &size) }
        b.setAttribute(pop, kAXPositionAttribute as String, wide ? axPoint(472, 224) : axPoint(at.x + size.width / 2 - 158 + (wrongAnchor ? 400 : 0), 225))
        b.setAttribute(pop, kAXSizeAttribute as String, axSize(316, 551))
        let rootBtn = b.element(id()), bassBtn = b.element(id()), types = b.element(id()), extGrid = b.element(id())
        rootButton = rootBtn
        for (el, d) in [(rootBtn, "근음, \(notes[root])"), (bassBtn, "베이스 음, 없음")] {
            b.setAttribute(el, kAXRoleAttribute as String, kAXButtonRole as String)
            b.setAttribute(el, kAXDescriptionAttribute as String, d)
        }
        if noteFault == "labelOnly" || noteFault == "splitValue" {
            b.setAttribute(rootBtn, kAXDescriptionAttribute, "근음")
            if noteFault == "splitValue" { b.setAttribute(rootBtn, kAXValueAttribute, notes[root]) }
        }
        if noteFault == "initialRoot" { b.setAttribute(rootBtn, kAXDescriptionAttribute as String, "근음, D") }
        for group in [content, types, extGrid] {
            b.setAttribute(group, kAXRoleAttribute as String, kAXGroupRole as String)
        }
        b.setAttribute(types, kAXDescriptionAttribute as String, "코드 유형")
        b.setAttribute(extGrid, kAXDescriptionAttribute as String, "확장")
        func mk(_ label: String, _ x: CGFloat, _ y: CGFloat) -> AXUIElement {
            let t = b.element(id())
            b.setAttribute(t, kAXRoleAttribute as String, kAXCheckBoxRole as String)
            b.setAttribute(t, kAXDescriptionAttribute as String, label + " ")
            b.setAttribute(t, kAXPositionAttribute as String, axPoint(x, y))
            b.setAttribute(t, kAXSizeAttribute as String, axSize(50, 32))
            toggles.append(t)
            return t
        }
        let typeLabels = ["메이저", "마이너", "서스테인 2", "서스테인 4", "5", "증", "감"]
        b.setChildren(types, typeLabels.enumerated().map { mk($1, 600 + CGFloat($0) * 60, 300) })
        let extLabels = ["♭5", "♯5", "6", "7", "메이저 7", "♭9", "9", "♯9", "11", "♯11", "♭13", "13"]
        b.setChildren(extGrid, extLabels.enumerated().map { mk($1, 600 + CGFloat($0) * 60, 400) })
        var controls = [rootBtn, types, extGrid, bassBtn]
        let field = b.element(id())
        b.setRole(field, "AXTextField")
        b.setAttribute(field, kAXValueAttribute, wrongField ? "c minor" : (slashField ?? (name == "c major" ? "C" : name)))
        controls.append(field)
        if editorHasLeafTextField { unreadableCell = field }
        b.setChildren(content, controls)
        b.setChildren(pop, [content])
        popover = pop
        syncToggles()
    }

    func syncToggles() {
        let typeWord = ["메이저": "major", "마이너": "minor", "서스테인 2": "sus2", "서스테인 4": "sus4", "5": "5", "증": "augmented", "감": "diminished"]
        let extWord = ["7": "7", "메이저 7": "major 7", "9": "9", "♭5": "flat 5", "11": "11", "13": "13"]
        for t in toggles {
            let d = (b.attributeValue(t, kAXDescriptionAttribute as String) as? String ?? "").trimmingCharacters(in: .whitespaces)
            let on = typeWord[d] == quality || extWord[d].map { exts.contains($0) } == true
            b.setAttribute(t, kAXValueAttribute as String, NSNumber(value: on ? 1 : 0))
        }
    }

    var groupUps: [CGPoint] = []

    func clicked(_ p: CGPoint) {
        lock.withLock { clicks.append(p) }
        for g in groups where popover == nil {
            guard let pos = b.attributeValue(g, kAXPositionAttribute as String) else { continue }
            var pt = CGPoint.zero
            AXValueGetValue(pos as! AXValue, .cgPoint, &pt)
            guard CGRect(x: pt.x, y: pt.y, width: 40, height: 24).contains(p) else { continue }
            groupUps.append(p)
            if groupUps.count == 2 {
                groupUps = []
                root = slashField == nil ? 0 : 3
                quality = "major"
                exts = []
                bass = slashField == nil ? nil : 8
                openEditor(for: g)
            }
        }
        if CGRect(x: 540, y: 200, width: 20, height: 20).contains(p), createWorks, shown {
            // Logic inserts at the playhead; the tests that stop short of it keep the measured bar 5.
            let at = moves.last?.split(separator: ".").compactMap { Int($0) } ?? [5, 1]
            let g = group(bar: at[0], beat: at[1], name: "c major")
            groups.append(g); root = 0; quality = "major"; exts = []; bass = nil
            if oneGroup { layoutOneGroup() }
            openEditor(for: g)
        }
        for t in toggles {
            guard let pos = b.attributeValue(t, kAXPositionAttribute as String) else { continue }
            var pt = CGPoint.zero
            AXValueGetValue(pos as! AXValue, .cgPoint, &pt)
            guard CGRect(x: pt.x, y: pt.y, width: 50, height: 32).contains(p) else { continue }
            let d = (b.attributeValue(t, kAXDescriptionAttribute as String) as? String ?? "").trimmingCharacters(in: .whitespaces)
            let typeWord = ["메이저": "major", "마이너": "minor", "서스테인 2": "sus2", "서스테인 4": "sus4", "5": "5", "증": "augmented", "감": "diminished"]
            let extWord = ["7": "7", "메이저 7": "major 7", "9": "9", "11": "11", "13": "13"]
            if let q = typeWord[d] { quality = q }
            if let e = extWord[d] { if let i = exts.firstIndex(of: e) { exts.remove(at: i) } else { exts.append(e) } }
            syncToggles()
        }
        relayout()
    }

    func pressed(_ el: AXUIElement, _ action: String) -> Bool {
        lock.withLock { presses.append(action) }
        if CFEqual(el, chordItem), !shown, changeProjectOnReveal {
            let other = b.element(id())
            b.setAttribute(other, kAXRoleAttribute as String, kAXWindowRole as String)
            b.setAttribute(other, kAXTitleAttribute as String, "Other")
            b.setChildren(other, [create, lane])
            b.setAttribute(app, kAXWindowsAttribute as String, [other] as CFArray)
            shown = true
            return false
        }
        if CFEqual(el, chordItem), idlePresses > 0 {
            idlePresses -= 1
            b.setAttribute(chordItem, kAXTitleAttribute as String, "코드 트랙 보기") // the refreshed title (LB-156)
            return true
        }
        if CFEqual(el, chordItem) {
            if fault == (shown ? .hide : .reveal) { return false }
            shown.toggle(); relayout()
            return !menuAnswersFailed
        }
        if action == kAXCancelAction as String, let popover, CFEqual(el, popover) { key(53); keys.removeLast(); return true }
        if CFEqual(el, create) { return true } // measured: success, nothing happens
        if let pop = popover, action == kAXPressAction as String {
            let d = b.attributeValue(el, kAXDescriptionAttribute as String) as? String ?? ""
            if d.hasPrefix("근음") || d.hasPrefix("베이스 음") {
                let isRoot = d.hasPrefix("근음")
                let m = b.element(id())
                b.setAttribute(m, kAXRoleAttribute as String, kAXMenuRole as String)
                var titles = isRoot ? notes + ["코드 없음"] : ["없음"] + notes
                if isRoot {
                    titles[3] = dTitle
                    if noteFault == "reordered" { titles.swapAt(3, 4) }
                } else if noteFault == "bass" {
                    titles.swapAt(9, 10) // F♯ and G♭ after None
                }
                b.setChildren(m, titles.enumerated().map { idx, t in
                    let it = b.element(70_000 + (isRoot ? 0 : 100) + idx)
                    b.setAttribute(it, kAXRoleAttribute as String, kAXMenuItemRole as String)
                    if !isRoot || idx != 2 || noteFault != "neighbor" {
                        b.setAttribute(it, kAXTitleAttribute as String, t)
                    }
                    if !isRoot || idx != 3 || noteFault != "unreadable" {
                        b.setAttribute(it, kAXEnabledAttribute as String, !(isRoot && idx == 3 && noteFault == "disabled"))
                    }
                    b.setAttribute(it, "isRoot", isRoot)
                    b.setAttribute(it, "index", idx)
                    return it
                })
                menu = m; relayout(); _ = pop; return true
            }
            if let isRoot = b.attributeValue(el, "isRoot") as? Bool, let idx = b.attributeValue(el, "index") as? Int {
                itemPresses += 1
                if isRoot {
                    root = idx
                    if let rootButton, noteFault != "stale" {
                        let title = idx == 3 ? dTitle : notes[idx]
                        if noteFault == "splitValue" {
                            b.setAttribute(rootButton, kAXValueAttribute, title)
                        } else if ["value", "title", "valueDescription", "empty", "conflict", "No Chord", "Kein Akkord"].contains(noteFault ?? "") {
                            b.setAttribute(rootButton, kAXDescriptionAttribute as String, "근음")
                            if let noteFault, ["No Chord", "Kein Akkord"].contains(noteFault) {
                                b.setAttribute(rootButton, kAXTitleAttribute as String, title)
                                b.setAttribute(rootButton, kAXValueAttribute as String, noteFault)
                            } else if noteFault == "valueDescription" {
                                b.setAttribute(rootButton, kAXValueDescriptionAttribute as String, title)
                            } else if noteFault != "empty" {
                                b.setAttribute(rootButton, noteFault == "title" ? kAXTitleAttribute as String : kAXValueAttribute as String, title)
                            }
                            if noteFault == "conflict" { b.setAttribute(rootButton, kAXTitleAttribute as String, "G") }
                        } else {
                            b.setAttribute(rootButton, kAXDescriptionAttribute as String, "근음, \(title)")
                        }
                    }
                } else { bass = idx == 0 ? nil : idx - 1 }
                menu = nil; relayout(); return notePressAnswered
            }
        }
        return true
    }

    func key(_ k: CGKeyCode) -> Bool {
        lock.withLock { keys.append(k) }
        if k == 53 && fault != .dismissal && !unreadableAfterEscape { popover = nil; menu = nil; toggles = []; relayout() }
        return true
    }

    func runtime() -> AXLogicProElements.Runtime {
        b.makeLogicRuntime(appElement: app, attributeValueResultHandler: { [self] el, key in
            if fault == .role, key == kAXRoleAttribute as String, groups.contains(where: { CFEqual($0, el) }) {
                return .failure(.init(raw: AXError.cannotComplete.rawValue))
            }
            return nil
        }, childrenResultHandler: { [self] el in
            if unreadableAfterEscape && !keys.isEmpty && CFEqual(el, window) {
                return .failure(.init(raw: AXError.cannotComplete.rawValue))
            }
            if let unreadableCell, CFEqual(el, unreadableCell) {
                return .failure(.init(raw: AXError.failure.rawValue))
            }
            if noLaneValue && CFEqual(el, lane) {
                return .failure(.init(raw: AXError.noValue.rawValue))
            }
            if let finalFault, keys.last == 53, popover == nil, CFEqual(el, lane) {
                dismissedReads += 1
                if dismissedReads >= 2, let chord = groups.first {
                    if finalFault == "lost" {
                        b.removeAttribute(chord, kAXHelpAttribute as String)
                    } else {
                        b.setAttribute(chord, kAXDescriptionAttribute as String, "코드 그룹 g major")
                    }
                }
            }
            if fault == .enumeration && CFEqual(el, lane) {
                return .failure(.init(raw: AXError.cannotComplete.rawValue))
            }
            if fault == .menu, let menu, CFEqual(el, menu) {
                menuReads += 1
                if menuReads > 1 { return .success([]) }
            }
            return nil
        }, setAttributeHandler: { _, _, _ in true },
                           performActionHandler: { [self] el, action in pressed(el, action) })
    }

    func mouse() -> AXMouseHelper.Runtime {
        AXMouseHelper.Runtime(
            postMouseEvent: { [self] type, p, _ in if type == .leftMouseUp { clicked(p) }; return true },
            postKeyEvent: { [self] k in key(k) },
            postUnicodeScalar: { _ in true }, sleepMicros: { [self] _ in
                if replaceEditor, let editing, popover != nil {
                    replaceEditor = false
                    openEditor(for: editing)
                    relayout()
                }
                if fault == .staleFrame { b.setAttribute(create, kAXPositionAttribute as String, axPoint(900, 200)) }
            })
    }
}

private func write(_ fake: ChordFake, _ params: [String: String]) async -> ChannelResult {
    await AccessibilityChannel.defaultWriteChord(params: params, runtime: fake.runtime(), mouse: fake.mouse(), drive: fake.drive(),
                                                 canPostEvents: { true }, sleep: { _ in })
}

@Suite("Issue1588 chord track")
struct Issue1588ChordTrackTests {
    @Test(arguments: [0, 2]) func expiredPreparationDoesNotSeek(afterReads: Int) async {
        let fake = ChordFake()
        let context = OperationTraceContext(mutationGateAcquired: true,
            menuChoiceRefusal: { _, _ in fake.positionReads >= afterReads ? .operationTimeout : nil })
        let reply = await OperationTraceContext.$current.withValue(context) {
            await write(fake, ["bar": "5", "root": "D", "quality": "major"])
        }
        #expect(fake.positionReads >= afterReads)
        #expect(fake.moves.isEmpty)
        #expect(decode(reply.message)["state"] as? String == "C")
    }

    @Test func interruptedAfterChordCreationReportsOnlyCreation() async {
        let reserved = SagaAbandonFlag()
        let admitted = SagaAbandonFlag()
        let context = OperationTraceContext(mutationGateAcquired: true, menuChoiceRefusal: { _, committing in
            if admitted.value { return .cancelled }
            if committing {
                #expect(reserved.value)
                admitted.set(true)
            }
            return nil
        }, reserveMenuCleanup: { reserved.set(true) })
        let reply = await OperationTraceContext.$current.withValue(context) {
            await write(ChordFake(), ["bar": "5", "root": "D", "quality": "major", "bass": "F#"])
        }
        let body = decode(reply.message)
        #expect(body["created_at_bar"] as? Int == 5)
        #expect(body["steps_confirmed"] as? [String] == ["create"])
        #expect(body["state"] as? String == "B")
    }

    /// Another app's window lies over the Create button: from the start, or once the playhead has moved.
    @Test(arguments: [false, true])
    func aCoveredButtonIsNotClicked(afterTheMove: Bool) async throws {
        let fake = ChordFake()
        fake.asking = InputGuard(
            pointRefusal: { _ in !afterTheMove || !fake.moves.isEmpty ? "a window of Other is on top" : nil },
            keyRefusal: { nil })
        let log = InputCutOff()
        let result = await InputCutOff.$current.withValue(log) {
            await AccessibilityChannel.defaultWriteChord(
                params: ["bar": "5", "root": "C", "quality": "major"], runtime: fake.runtime(),
                mouse: fake.guardedMouse(), drive: fake.drive(), canPostEvents: { true }, sleep: { _ in })
        }
        let answer = try #require(InputCutOff.answer(result.message, for: log.seen))
        let body = try #require(sharedJSONObject(answer.text))
        #expect(fake.clicks.isEmpty)
        #expect(fake.keys.isEmpty)
        #expect(!fake.shown)
        #expect(fake.groups.isEmpty)
        if afterTheMove {
            #expect(fake.moves == ["5.1.1.1"])
            #expect(log.seen.sent == 1)
            #expect(body["state"] as? String == "B")
            let retry = try #require(body["safe_to_retry"] as? Bool)
            #expect(!retry)
        } else {
            #expect(fake.moves.isEmpty)
            #expect(fake.position == "2.3.1.1")
            #expect(fake.displayRestores == 0)
            #expect(log.seen.sent == 0)
            #expect(body["state"] as? String == "C")
            #expect(body["error"] as? String == "logic_not_frontmost")
        }
    }

    /// One whole write; a window appears after `count` events or started scripts. Returns what went out.
    private func timeline(coveredAfter count: Int, existing: [Int]) async throws
        -> (sent: [String], state: String?, cause: String?, editorOpen: Bool, said: [String: Any]?) {
        let fake = ChordFake(existingAt: existing)
        let covered: @Sendable () -> String? = { fake.timeline.count >= count ? "a window of Other is in front" : nil }
        fake.asking = InputGuard(pointRefusal: { _ in covered() }, keyRefusal: covered)
        let log = InputCutOff()
        let result = await InputCutOff.$current.withValue(log) {
            await AccessibilityChannel.defaultWriteChord(
                params: ["bar": "5", "root": "D", "quality": "minor", "extensions": "7", "replace_existing": "true"],
                runtime: fake.runtime(), mouse: fake.guardedMouse(), drive: fake.drive(),
                canPostEvents: { true }, sleep: { _ in })
        }
        let text = InputCutOff.answer(result.message, for: log.seen)?.text ?? result.message
        return (fake.timeline, sharedJSONObject(text)?["state"] as? String, log.seen.cause, fake.popover != nil, sharedJSONObject(text))
    }

    /// After the window nothing goes out, whatever the write still had to put back: no script that returns
    /// the playhead, no Escape that closes the editor. Only the release of a button that is down.
    @Test(arguments: [[], [5]] as [[Int]])
    func nothingGoesOutAfterAWindowAppears(existing: [Int]) async throws {
        let whole = try await timeline(coveredAfter: .max, existing: existing)
        #expect(whole.state == "A")
        #expect(whole.cause == nil)
        #expect(whole.sent.contains("key53"), "the write closes its editor with Escape")
        #expect(whole.sent.filter { $0 == "script" }.count == (existing.isEmpty ? 2 : 0), "the playhead there and back")
        for count in whole.sent.indices.dropFirst() {
            let run = try await timeline(coveredAfter: count, existing: existing)
            let before = Array(whole.sent[..<count])
            #expect(run.sent == before + (before.last == "down" ? ["up"] : []), "a window after \(count) of \(whole.sent)")
            #expect(run.cause != nil)
            #expect(!run.editorOpen, "its own editor was left open after \(count) of \(whole.sent)")
            if before.contains("down") {
                #expect(run.said?["observed_at_bar"] is [String], "after \(count) of \(whole.sent): \(run.said ?? [:])")
            }
        }
    }

    /// The playhead goes to the beat, and only a chord read back on that beat is State A. A chord on
    /// the bar's first beat is another slot: it neither refuses the write nor is it touched.
    @Test func aChordIsWrittenOnTheRequestedBeat() async throws {
        let fake = ChordFake(existingAt: [5])
        let body = decode((await write(fake, ["bar": "5", "beat": "3", "root": "D", "quality": "minor"])).message)
        #expect(body["state"] as? String == "A", "\(body)")
        #expect(body["beat"] as? Int == 3)
        #expect(body["created_at_beat"] as? Int == 3)
        #expect(fake.moves.first == "5.3.1.1")
        let names = fake.groups.map { fake.b.attributeValue($0, kAXDescriptionAttribute as String) as? String }
        #expect(names == ["코드 그룹 c major", "코드 그룹 d minor"])
    }

    /// In a scrolled view the lane, as long as the song, starts far left of its header.
    @Test func aChordIsWrittenInAScrolledView() async throws {
        let fake = ChordFake()
        fake.b.setAttribute(fake.lane, kAXPositionAttribute as String, axPoint(-3000, 198))
        fake.b.setAttribute(fake.lane, kAXSizeAttribute as String, axSize(9000, 26))
        let body = decode((await write(fake, ["bar": "5", "root": "D", "quality": "minor"])).message)
        #expect(body["state"] as? String == "A", "\(body)")
    }

    /// A chord scrolled out of view has no point on the screen to double-click.
    @Test func aChordOutOfViewIsBroughtIntoViewToBeReplaced() async throws {
        let fake = ChordFake(existingAt: [5])
        fake.b.setAttribute(fake.window, kAXPositionAttribute as String, axPoint(0, 0))
        fake.b.setAttribute(fake.window, kAXSizeAttribute as String, axSize(1400, 900))
        let chord = fake.groups[0]
        let inView = try #require(fake.b.attributeValue(chord, kAXPositionAttribute as String))
        fake.b.setAttribute(chord, kAXPositionAttribute as String, axPoint(5000, 200))
        fake.whenPlayheadMoves = { fake.b.setAttribute(chord, kAXPositionAttribute as String, inView) }
        fake.b.setAttribute(fake.create, kAXPositionAttribute as String, axPoint(440, 200))
        let body = decode((await write(fake, ["bar": "5", "root": "D", "quality": "minor", "replace_existing": "true"])).message)
        #expect(body["state"] as? String == "A", "\(body)")
        #expect(fake.moves == ["5.1.1.1", "2.3.1.1"], "there and back")
        #expect(try #require(body["playhead_restored"] as? Bool))
    }

    /// A click that is not sent says which check stopped it.
    @Test func aRefusedClickNamesItsCheck() async throws {
        let covered = ChordFake(existingAt: [5])
        covered.fault = .hit
        let request = ["bar": "5", "root": "D", "quality": "minor", "replace_existing": "true"]
        let body = decode((await write(covered, request)).message)
        #expect(body["state"] as? String == "C", "\(body)")
        #expect(try #require(body["click_refused_by"] as? String).hasPrefix("covered at "))
        #expect(try #require(body["hint"] as? String).contains("covered at "))
        #expect(covered.clicks.isEmpty)
    }

    @Test func aPressThatOnlyRefreshedTheMenuItemIsRepeatedOnce() async throws {
        let fake = ChordFake()
        fake.idlePresses = 1
        let body = decode((await write(fake, ["bar": "5", "root": "D", "quality": "minor"])).message)
        #expect(body["state"] as? String == "A", "\(body)")
        #expect(!fake.shown)
    }

    private func names(_ fake: ChordFake) async throws -> [String] {
        let read = decode((await AccessibilityChannel.defaultReadChords(runtime: fake.runtime(), sleep: { _ in })).message)
        return try #require(read["chords"] as? [[String: Any]]).map { "\($0["start_bar"] ?? "").\($0["start_beat"] ?? "") \($0["name"] ?? "")" }
    }

    /// Logic puts a chord made within the length of another into the same group.
    @Test func aSecondAndAThirdChordJoinTheGroupOfTheFirst() async throws {
        let fake = ChordFake()
        fake.oneGroup = true
        fake.groups = [fake.group(bar: 5, name: "d minor")]
        for (beat, root, quality) in [("3", "G", "major"), ("4", "E", "minor")] {
            let body = decode((await write(fake, ["bar": "5", "beat": beat, "root": root, "quality": quality])).message)
            #expect(body["state"] as? String == "A", "\(body)")
        }
        #expect(try await names(fake) == ["5.1 d minor", "5.3 g major", "5.4 e minor"])
    }

    @Test(arguments: [("1", ["5.1 a major", "5.3 g major"]), ("3", ["5.1 d minor", "5.3 a major"])], [0, -329])
    func oneOfTwoChordsInAGroupIsReplaced(replaced: (beat: String, expected: [String]), innerPlaceIsOffBy: CGFloat) async throws {
        let (beat, expected) = replaced
        let fake = ChordFake()
        fake.oneGroup = true
        fake.innerPlaceIsOffBy = innerPlaceIsOffBy
        fake.groups = [fake.group(bar: 5, name: "d minor"), fake.group(bar: 5, beat: 3, name: "g major")]
        let request = ["bar": "5", "beat": beat, "root": "A", "quality": "major"]
        #expect(decode((await write(fake, request)).message)["error"] as? String == "slot_occupied")
        let body = decode((await write(fake, request.merging(["replace_existing": "true"]) { _, new in new })).message)
        #expect(body["state"] as? String == "A", "\(body)")
        #expect(try await names(fake) == expected)
    }

    @Test(arguments: ["D/F♯", "D/G♭", "C/F♯", "D", "D/F♯/A", "Dm/F♯"])
    func slashEditorMustMatchBothNotes(_ field: String) async throws {
        let fake = ChordFake()
        fake.oneGroup = true
        fake.slashField = field
        fake.groups = [fake.group(bar: 5, name: "c major"), fake.group(bar: 5, beat: 3, name: "d major/f sharp")]
        let result = await write(fake, ["bar": "5", "beat": "3", "root": "E", "quality": "minor", "replace_existing": "true"])
        let match = field == "D/F♯"
        #expect(decode(result.message)["state"] as? String == (match ? "A" : "B"))
        #expect(try await names(fake) == ["5.1 c major", match ? "5.3 e minor" : "5.3 d major/f sharp"])
        if !match { #expect(fake.itemPresses == 0) }
    }

    @Test func theHelpOfAGroupGivesEachChordItsPlace() {
        let help = "코드 그룹은 5 마디 에서 시작하여 7 마디 , c minor 7 9 5 마디 , c minor 5 마디 3 비트 , c minor 6 마디 2 비트 에서 끝납니다. 코드. "
        #expect(AccessibilityChannel.chordStarts(of: ["c minor 7 9", "c minor", "c minor"], inHelp: help)
            == [.init(bar: 5, beat: 1), .init(bar: 5, beat: 3), .init(bar: 6, beat: 2)])
        #expect(AccessibilityChannel.chordStarts(of: ["d major"], inHelp: help) == [nil])
    }

    @Test(arguments: ["5 mystery", "5 beats 6 bars", "5 bars 3 beats 2 mystery"])
    func unprovedPositionPreventsReplacement(_ help: String) async throws {
        let fake = ChordFake()
        let group = fake.group(bar: 5, name: "c major")
        fake.groups = [group]
        fake.b.setAttribute(group, kAXHelpAttribute as String, help)
        let request = ["bar": "5", "root": "D", "quality": "major", "replace_existing": "true"]
        let result = await write(fake, request)
        #expect(decode(result.message)["error"] as? String == "readback_unavailable")
        #expect(fake.clicks.isEmpty && fake.moves.isEmpty)
    }

    @Test func aBeatThatHasAChordIsRefusedWithoutAWrite() async throws {
        let fake = ChordFake()
        fake.groups = [fake.group(bar: 5, beat: 3, name: "c major")]
        let body = decode((await write(fake, ["bar": "5", "beat": "3", "root": "D", "quality": "minor"])).message)
        #expect(body["error"] as? String == "slot_occupied", "\(body)")
        #expect(fake.clicks.isEmpty)
        #expect(fake.moves.isEmpty)
    }

    @Test("a start names its beat, and the end bar is never taken for one", arguments: [
        ("코드 그룹은 5 마디 3 비트 에서 시작하여 6 마디 , c major 5 마디 에서 끝납니다.", 5, 3, ""),
        ("코드 그룹은 5 마디 3 비트 2 디비전 121 틱 에서 시작하여 6 마디 에서 끝납니다.", 5, 3, "2.121"),
        ("Chord group starts at 5 bars 2 beats  and ends at 6 bars , c major 5 bars .", 5, 2, ""),
        ("코드 그룹은 12 마디 에서 시작하여 13 마디 2 비트 에서 끝납니다.", 12, 1, ""),
    ])
    func startsNameTheirBeat(help: String, bar: Int, beat: Int, remainder: String) {
        #expect(AccessibilityChannel.chordStart(fromHelp: help) == .init(bar: bar, beat: beat, remainder: remainder))
    }

    @Test("expected names follow Logic's measured readback")
    func expectedNames() throws {
        let dSlashFs = try #require(AccessibilityChannel.parseChordRequest(["bar": "5", "root": "D", "quality": "major", "bass": "F#"]))
        #expect(dSlashFs.expectedName == "d major/f sharp")
        let bbMaj7 = try #require(AccessibilityChannel.parseChordRequest(
            ["bar": "9", "root": "Bb", "quality": "major", "extensions": "maj7", "bass": "F♯"]))
        #expect(bbMaj7.expectedName == "b flat major major 7/f sharp")
        let cs = try #require(AccessibilityChannel.parseChordRequest(
            ["bar": "1", "root": "c#", "quality": "minor", "extensions": "13,b5,9,7"]))
        #expect(cs.expectedName == "c sharp minor 7 9 13 flat 5")
        #expect(AccessibilityChannel.parseChordRequest(["bar": "0", "root": "C", "quality": "major"]) == nil)
        #expect(AccessibilityChannel.parseChordRequest(["bar": "1", "root": "H", "quality": "major"]) == nil)
        #expect(AccessibilityChannel.parseChordRequest(["bar": "1", "root": "C", "quality": "dom"]) == nil)
        #expect(AccessibilityChannel.parseChordRequest(["bar": "1", "root": "C", "quality": "major", "extensions": "7,7"]) == nil)
        #expect(AccessibilityChannel.chordNoteIndex("B") == 16)
        #expect(AccessibilityChannel.chordNoteIndex("b") == 16)
    }

    @Test("group names and start bars parse in Korean, English and Simplified Chinese")
    func parsing() {
        #expect(AccessibilityChannel.chordName(fromGroupDescription: "코드 그룹 d major/f sharp") == "d major/f sharp")
        #expect(AccessibilityChannel.chordName(fromGroupDescription: "chord group c minor 7") == "c minor 7")
        #expect(AccessibilityChannel.chordName(fromGroupDescription: "和弦组“c major”") == "c major")
        #expect(AccessibilityChannel.chordName(fromGroupDescription: "c major") == nil)
        #expect(AccessibilityChannel.chordStart(fromHelp: "코드 그룹은 5 마디 에서 시작하여 6 마디 , c major 5 마디 에서 끝납니다.") == .init(bar: 5, beat: 1))
        #expect(AccessibilityChannel.chordStart(fromHelp: "Chord group starts at 9 bars  and ends at 10 bars , c major 9 bars .") == .init(bar: 9, beat: 1))
    }

    @Test("writes D/F# with clicks and menu picks, reads it back, hides the Chord Track again", arguments: [true, false])
    func writesAndReadsBack(answered: Bool) async throws {
        let fake = ChordFake()
        fake.notePressAnswered = answered
        let result = await write(fake, ["bar": "5", "root": "D", "quality": "major", "bass": "F#"])
        let body = decode(result.message)
        #expect(body["state"] as? String == "A", "\(body)")
        #expect(fake.itemPresses == 2)
        #expect(body["observed"] as? String == "d major/f sharp")
        #expect(try #require(body["chord_track_restored"] as? Bool))
        #expect(try #require(body["editor_closed"] as? Bool))
        #expect(!fake.shown)
        #expect(fake.keys == [53])
    }

    @Test(arguments: ["reordered", "disabled", "unreadable", "stale"])
    func unverifiedRootStopsBeforeQuality(fault: String) async throws {
        let fake = ChordFake()
        fake.noteFault = fault
        let body = decode(await write(fake, ["bar": "5", "root": "D", "quality": "minor"]).message)
        #expect(body["state"] as? String == "B")
        #expect(body["steps_confirmed"] as? [String] == [])
        #expect(!(try #require(body["success"] as? Bool)))
        #expect(fake.itemPresses == (fault == "stale" ? 1 : 0))
        #expect(fake.quality == "major")
    }

    // #1588 (9f13e49ce): a matching creation must be verified without pressing the root again.
    @Test(arguments: ["labelOnly", "splitValue"], ["C", "D"])
    func rootLabelWithoutInlineNote(fault: String, root: String) async {
        let fake = ChordFake()
        fake.noteFault = fault
        let body = decode(await write(fake, ["bar": "3", "root": root, "quality": "major"]).message)
        #expect(body["state"] as? String == "A")
        #expect(body["observed"] as? String == root.lowercased() + " major")
        #expect(fake.itemPresses == (root == "C" ? 0 : 2))
    }

    @Test func creationAlreadyShowingRequestedChordDoesNotRepressRoot() async {
        let fake = ChordFake()
        let body = decode(await write(fake, ["bar": "3", "root": "C", "quality": "major"]).message)
        #expect(body["state"] as? String == "A")
        #expect(body["observed"] as? String == "c major")
        #expect(fake.itemPresses == 0)
        #expect(body["steps_confirmed"] as? [String] == [])
    }

    @Test(arguments: ["anchor", "field", "root"])
    func matchingCreationRequiresItsOwnEditor(fault: String) async throws {
        let fake = ChordFake()
        fake.wrongAnchor = fault == "anchor"
        fake.wrongField = fault == "field"
        if fault == "root" { fake.noteFault = "initialRoot" }
        let body = decode(await write(fake, ["bar": "3", "root": "C", "quality": "major"]).message)
        #expect(body["state"] as? String == "B")
        #expect(fake.itemPresses == 0 && fake.keys.isEmpty)
        #expect(fake.popover != nil)
    }

    @Test func matchingExistingChordNeedsNoEditor() async throws {
        let fake = ChordFake(existingAt: [5])
        let body = decode(await write(fake, ["bar": "5", "root": "C", "quality": "major", "replace_existing": "true"]).message)
        #expect(body["state"] as? String == "A")
        #expect(!(try #require(body["write_attempted"] as? Bool)))
        #expect(fake.clicks.isEmpty && fake.itemPresses == 0 && fake.moves.isEmpty)
    }

    @Test(arguments: ["value", "title", "valueDescription", "empty", "conflict", "No Chord", "Kein Akkord"])
    func labelOnlyRootButton(source: String) async throws {
        let fake = ChordFake()
        fake.noteFault = source
        let body = decode(await write(fake, ["bar": "5", "root": "D", "quality": "minor"]).message)
        let proven = ["value", "title", "valueDescription"].contains(source)
        #expect(body["state"] as? String == (proven ? "A" : "B"))
        let success = try #require(body["success"] as? Bool)
        if proven { #expect(success) } else { #expect(!success) }
        #expect(fake.itemPresses == (proven ? 2 : 1))
    }

    @Test func unverifiedChordTrackReadIsNotSuccess() async throws {
        let fake = ChordFake(existingAt: [5])
        fake.fault = .hide
        let result = await AccessibilityChannel.defaultReadChords(runtime: fake.runtime(), sleep: { _ in })
        let body = decode(result.message)
        #expect(body["state"] as? String == "B")
        #expect(!(try #require(body["success"] as? Bool)))
        let router = ChannelRouter()
        await router.register(MockChannel(id: .accessibility, successEnvelope: result.message))
        let dispatched = await EditDispatcher.handle(command: "read_chords", params: [:], router: router, cache: StateCache())
        #expect(try #require(dispatched.isError))
    }

    @Test func unverifiedEditSurvivesTracingAndInputCutOff() throws {
        let raw = AccessibilityChannel.unverifiedEdit1588(reason: .readbackUnavailable, extras: ["write_attempted": true])
        let traced = HonestContract.addExtras(["trace_id": "trace"], into: raw)
        #expect(decode(traced)["trace_id"] as? String == "trace")
        let answer = try #require(InputCutOff.answer(traced, for: .init(sent: 1, cause: "covered")))
        let body = decode(answer.text)
        #expect(body["state"] as? String == "B")
        #expect(!(try #require(body["success"] as? Bool)))
        #expect(answer.isError)
        let refused = HonestContract.encodeStateC(error: .axWriteFailed)
        #expect(HonestContract.addExtras(["trace_id": "trace"], into: refused) == refused)
    }

    @Test func delayedRootPublicationDoesNotRepeatPress() async {
        let fake = ChordFake()
        fake.noteFault = "stale"
        let result = await AccessibilityChannel.defaultWriteChord(params: ["bar": "5", "root": "D", "quality": "major"],
            runtime: fake.runtime(), mouse: fake.mouse(), drive: fake.drive(), canPostEvents: { true },
            sleep: { delay in
                if delay == 100_000_000, fake.itemPresses == 1, let button = fake.rootButton {
                    fake.b.setAttribute(button, kAXDescriptionAttribute as String, "근음, D")
                }
            })
        #expect(decode(result.message)["state"] as? String == "A")
        #expect(fake.itemPresses == 2)
    }

    @Test func reorderedBassPreservesSpelling() async {
        let fake = ChordFake()
        fake.noteFault = "bass"
        let body = decode(await write(fake, ["bar": "5", "root": "D", "quality": "major", "bass": "F#"]).message)
        #expect(body["state"] as? String == "B")
        #expect(body["steps_confirmed"] as? [String] == ["root", "quality"])
        #expect(fake.itemPresses == 1)
    }

    @Test(arguments: ["Re", "Ré"])
    func localizedRootWithUnreadableNeighbor(title: String) async {
        let fake = ChordFake()
        fake.dTitle = title
        fake.noteFault = "neighbor"
        let body = decode(await write(fake, ["bar": "5", "root": "D", "quality": "minor"]).message)
        #expect(body["state"] as? String == "A")
        #expect(body["observed"] as? String == "d minor")
    }

    @Test("a minor seventh reads back with its extension")
    func minorSeventh() async {
        let fake = ChordFake(shown: true)
        let result = await write(fake, ["bar": "5", "root": "C", "quality": "minor", "extensions": "7"])
        let body = decode(result.message)
        #expect(body["state"] as? String == "A", "\(body)")
        #expect(body["observed"] as? String == "c minor 7")
        #expect(fake.shown)
    }

    @Test("a chord already at the bar is refused before any click without replace_existing")
    func occupiedRefused() async throws {
        let fake = ChordFake(existingAt: [5])
        let result = await write(fake, ["bar": "5", "root": "D", "quality": "minor"])
        let body = decode(result.message)
        #expect(!result.isSuccess)
        #expect(body["error"] as? String == "slot_occupied" || (body["error"] as? [String: Any])?["code"] as? String == "slot_occupied" || result.message.contains("slot_occupied"))
        #expect(!(try #require(body["write_attempted"] as? Bool)))
        #expect(fake.moves.isEmpty)
        #expect(fake.clicks.isEmpty)
        #expect(!fake.shown)
    }

    @Test("replace_existing edits the chord already at the bar through its editor")
    func replaceExisting() async {
        let fake = ChordFake(existingAt: [5])
        let result = await write(fake, ["bar": "5", "root": "G", "quality": "minor", "replace_existing": "true"])
        let body = decode(result.message)
        #expect(body["state"] as? String == "A", "\(body)")
        #expect(body["observed"] as? String == "g minor")
        #expect(fake.moves.isEmpty)
        #expect(fake.groups.count == 1)
        #expect(!fake.shown)
    }

    @Test("Create Chord that adds nothing is reported, not claimed")
    func createDoesNothing() async throws {
        let fake = ChordFake()
        fake.createWorks = false
        let result = await write(fake, ["bar": "5", "root": "C", "quality": "major"])
        #expect(decode(result.message)["state"] as? String == "B")
        #expect(try #require(decode(result.message)["write_attempted"] as? Bool))
        #expect(fake.position == "2.3.1.1")
        #expect(!fake.shown)
    }

    @Test func secondHitLostStopsReplacement() async throws {
        let fake = ChordFake(existingAt: [5])
        fake.loseSecondHit = true
        let result = await write(fake, ["bar": "5", "root": "G", "quality": "minor", "replace_existing": "true"])
        let body = decode(result.message)
        #expect(body["state"] as? String == "B")
        #expect(try #require(body["write_attempted"] as? Bool))
        #expect(fake.clicks.count == 1)
        #expect(fake.moves.isEmpty)
        #expect(!fake.shown)
    }

    @Test(arguments: [false, true])
    func anotherChordEditorIsNeverAdopted(replace: Bool) async throws {
        let fake = ChordFake(existingAt: replace ? [5, 9] : [9])
        fake.wrongAnchor = true
        let result = await write(fake, ["bar": "5", "root": "G", "quality": "minor", "replace_existing": "true"])
        #expect(decode(result.message)["state"] as? String == "B")
        #expect(fake.itemPresses == 0)
        #expect(fake.keys.isEmpty)
        #expect(fake.popover == nil)
        #expect(fake.clicks.count == (replace ? 2 : 1))
        let reading = try #require(decode(result.message)["editor_observation"] as? [String: Any])
        #expect(reading["popover"] != nil)
        #expect(reading["lane"] != nil)
    }

    @Test func matchingAnchorInAnotherWindowIsNotTheEditor() async throws {
        let fake = ChordFake()
        fake.foreignPopoverWindow = true
        let result = await write(fake, ["bar": "5", "root": "G", "quality": "minor"])
        #expect(decode(result.message)["state"] as? String == "B")
        #expect(fake.itemPresses == 0)
        #expect(fake.keys.isEmpty)
        #expect(fake.clicks.count == 1)
    }

    @Test func unreadableWindowCannotCertifyDismissal() async throws {
        let fake = ChordFake()
        fake.unreadableAfterEscape = true
        let result = await write(fake, ["bar": "5", "root": "C", "quality": "minor"])
        let body = decode(result.message)
        #expect(body["state"] as? String == "B")
        #expect(!(try #require(body["editor_closed"] as? Bool)))
        #expect(fake.keys.count == 1)
    }

    @Test func transportStartingDuringTraversalPreventsInitialSeek() async {
        let fake = ChordFake()
        fake.startAfterFirstReading = true
        _ = await write(fake, ["bar": "5", "root": "C", "quality": "minor"])
        #expect(fake.moves.isEmpty)
        #expect(fake.clicks.isEmpty)
    }

    @Test func unconfirmedCleanupDeliveryCannotCertifyRestoration() async throws {
        let fake = ChordFake()
        fake.cleanupDeliveryFailed = true
        let result = await write(fake, ["bar": "5", "root": "C", "quality": "minor"])
        let body = decode(result.message)
        #expect(fake.position == "2.3.1.1")
        #expect(body["state"] as? String == "B")
        #expect(!(try #require(body["playhead_restored"] as? Bool)))
    }

    @Test func cancellationAfterSeekStillRestoresStoppedPlayhead() async {
        let fake = ChordFake()
        fake.cancelOnMove = true
        await Task { _ = await write(fake, ["bar": "5", "root": "C", "quality": "minor"]) }.value
        #expect(fake.moves == ["5.1.1.1", "2.3.1.1"])
        #expect(fake.clicks.isEmpty)
    }

    @Test func activeTransportPreventsCleanupSeek() async throws {
        let fake = ChordFake()
        fake.transportStarted = true
        let result = await write(fake, ["bar": "5", "root": "C", "quality": "minor"])
        let body = decode(result.message)
        #expect(body["state"] as? String == "B")
        #expect(!(try #require(body["playhead_restored"] as? Bool)))
        #expect(fake.moves == ["5.1.1.1"])
    }

    @Test(arguments: [false, true])
    func revealFailureCannotHideAnotherProjectsLane(writing: Bool) async throws {
        let fake = ChordFake()
        fake.changeProjectOnReveal = true
        let result: ChannelResult
        if writing {
            result = await write(fake, ["bar": "5", "root": "C", "quality": "minor"])
        } else {
            result = await AccessibilityChannel.defaultReadChords(runtime: fake.runtime(), sleep: { _ in })
        }
        #expect(fake.presses.count == 1)
        #expect(!(try #require(decode(result.message)["chord_track_restored"] as? Bool)))
        #expect(fake.clicks.isEmpty && fake.moves.isEmpty)
    }

    /// #1991: Logic answers some presses as failed although they took. The lane decides.
    @Test func menuPressesAnsweredAsFailedStillShowAndHideTheChordTrack() async throws {
        let fake = ChordFake()
        fake.menuAnswersFailed = true
        let body = decode(await write(fake, ["bar": "5", "root": "C", "quality": "minor"]).message)
        #expect(body["state"] as? String == "A")
        #expect(try #require(body["chord_track_restored"] as? Bool))
        #expect(!fake.shown)
    }

    @Test func replacementPopoverReceivesNeitherToggleNorEscape() async throws {
        let fake = ChordFake()
        fake.replaceEditor = true
        let result = await write(fake, ["bar": "5", "root": "G", "quality": "minor"])
        let body = decode(result.message)
        #expect(body["state"] as? String == "B")
        #expect(!(try #require(body["editor_closed"] as? Bool)))
        #expect(fake.clicks.count == 1)
        #expect(fake.keys.isEmpty)
    }

    @Test(arguments: ChordFake.Fault.allCases)
    fileprivate func injectedFailure(_ fault: ChordFake.Fault) async throws {
        let unreadable = fault == .enumeration || fault == .role
        let fake = ChordFake(existingAt: unreadable ? [5] : [])
        fake.fault = fault
        if fault == .header { fake.b.setAttribute(fake.create, kAXPositionAttribute as String, axPoint(540, 300)) }
        if unreadable {
            let read = await AccessibilityChannel.defaultReadChords(runtime: fake.runtime(), sleep: { _ in })
            #expect(decode(read.message)["state"] as? String == "C")
            #expect(!fake.shown)
        }
        let result = await write(fake, ["bar": "5", "root": "C", "quality": "minor"])
        let body = decode(result.message)
        #expect(body["state"] as? String != "A")
        switch fault {
        case .reveal, .header, .enumeration, .role, .unverifiedMove, .wrongPosition, .hit, .staleFrame:
            #expect(fake.clicks.isEmpty)
            #expect(!(try #require(body["write_attempted"] as? Bool)))
        case .restore, .dismissal, .menu, .hide:
            #expect(body["state"] as? String == "B")
            #expect((try #require(body["write_attempted"] as? Bool)))
        }
        if unreadable || fault == .reveal || fault == .header { #expect(fake.moves.isEmpty); #expect(!fake.shown) }
        if fault != .restore { #expect(fake.position == "2.3.1.1") }
        if fault == .menu { #expect(fake.itemPresses == 0) }
        if fault == .restore { #expect(!(try #require(body["playhead_restored"] as? Bool))) }
        if fault == .dismissal { #expect(!(try #require(body["editor_closed"] as? Bool))) }
        if fault == .hide { #expect(!(try #require(body["chord_track_restored"] as? Bool))) }
    }

    @Test(arguments: ["lost", "changed"])
    func cleanupCannotCertifyAnEarlierChord(fault: String) async throws {
        let fake = ChordFake()
        fake.finalFault = fault
        let result = await write(fake, ["bar": "5", "root": "D", "quality": "minor"])
        let body = decode(result.message)
        #expect(fake.dismissedReads >= 2)
        #expect(body["state"] as? String == "B")
        #expect(!(try #require(body["safe_to_retry"] as? Bool)))
        if fault == "lost" {
            #expect(body["observed_at_bar"] is NSNull)
        } else {
            #expect(body["observed_at_bar"] as? [String] == ["g major"])
        }
    }

    @Test("a readback that differs from the request is State B")
    func mismatchIsStateB() async throws {
        let fake = ChordFake()
        // The fake has no 6 behaviour, so a requested 6 never shows up in the name.
        let result = await write(fake, ["bar": "5", "root": "C", "quality": "major", "extensions": "6"])
        let body = decode(result.message)
        let safeToRetry = try #require(body["safe_to_retry"] as? Bool)
        #expect(!safeToRetry)
        #expect(body["state"] as? String == "B")
        #expect((try #require(body["write_attempted"] as? Bool)))
    }

    @Test(arguments: ["success", "slow", "partial", "unsettled", "restore"])
    func compactPositionNeedsVerifiedDisplayAndCleanup(outcome: String) async throws {
        let fake = ChordFake()
        fake.compactDisplay = true
        fake.displayFault = outcome
        let original = fake.position
        let result = await write(fake, ["bar": "5", "root": "C", "quality": "minor"])
        let body = decode(result.message)
        #expect(fake.displayRestores == 1)
        #expect(fake.position == original)
        let restored = try #require(body["display_mode_restored"] as? Bool)
        if outcome == "restore" {
            #expect(!restored)
        } else {
            #expect(restored)
        }
        if outcome == "success" || outcome == "slow" {
            #expect(body["state"] as? String == "A")
        } else if outcome == "restore" {
            #expect(body["state"] as? String == "B")
            let retry = try #require(body["safe_to_retry"] as? Bool)
            #expect(!retry)
        } else {
            #expect(body["state"] as? String != "A")
            #expect(fake.moves.isEmpty && fake.clicks.isEmpty)
        }
    }

    @Test func noLaneValueRequiresZeroCountAndAnExplicitEmptySelection() async throws {
        let fake = ChordFake(shown: true)
        fake.noLaneValue = true
        func readState() async -> String? {
            let result = await AccessibilityChannel.defaultReadChords(runtime: fake.runtime(), sleep: { _ in })
            return decode(result.message)["state"] as? String
        }
        #expect(await readState() == "C")
        fake.b.setAttribute(fake.lane, kAXSelectedChildrenAttribute as String, [AXUIElement]())
        #expect(await readState() == "A")
        let occupied = fake.group(bar: 5, name: "c major")
        fake.b.setAttribute(fake.lane, kAXSelectedChildrenAttribute as String, [occupied])
        #expect(await readState() == "C")
        fake.b.setChildren(fake.lane, [occupied])
        fake.b.setAttribute(fake.lane, kAXSelectedChildrenAttribute as String, [AXUIElement]())
        #expect(await readState() == "C")
        let result = await write(fake, ["bar": "5", "root": "C", "quality": "minor"])
        #expect(decode(result.message)["state"] as? String != "A")
        #expect(fake.clicks.isEmpty && fake.moves.isEmpty)
    }

    @Test func nestedGlobalTrackAreaExposesChordLaneWithoutReadingItsGroupsForVisibility() async throws {
        let fake = ChordFake(shown: true, existingAt: [5])
        let scroll = fake.b.element(fake.id()), global = fake.b.element(fake.id())
        fake.b.setAttribute(scroll, kAXRoleAttribute as String, kAXScrollAreaRole as String)
        fake.b.setAttribute(global, kAXRoleAttribute as String, kAXLayoutAreaRole as String)
        fake.b.setChildren(fake.window, [fake.create, scroll])
        fake.b.setChildren(scroll, [global])
        fake.b.setChildren(global, [fake.lane])

        let result = await AccessibilityChannel.defaultReadChords(runtime: fake.runtime(), sleep: { _ in })
        let body = decode(result.message)
        #expect(body["state"] as? String == "A")
        #expect(body["count"] as? Int == 1)
        #expect(fake.shown)

        fake.fault = .enumeration
        let failed = await AccessibilityChannel.defaultReadChords(runtime: fake.runtime(), sleep: { _ in })
        #expect(decode(failed.message)["state"] as? String == "C")
        let restored = try #require(decode(failed.message)["chord_track_restored"] as? Bool)
        #expect(restored)
        #expect(fake.shown)
    }

    @Test(arguments: [false, true])
    func fittedChordUsesTheAnchorAndChecksTheField(wrongField: Bool) async throws {
        let fake = ChordFake()
        fake.wide = true
        fake.wrongField = wrongField
        let result = await write(fake, ["bar": "3", "root": "D", "quality": "major"])
        let body = decode(result.message)
        #expect(body["state"] as? String == (wrongField ? "B" : "A"))
        if wrongField {
            let reading = try #require(body["editor_observation"] as? [String: Any])
            #expect(reading["stage"] as? String == "field")
            #expect(reading["field"] as? String == "c minor")
            #expect(reading["expected"] as? String == "c major")
        } else {
            #expect(body["editor_observation"] == nil)
        }
        #expect(fake.itemPresses == (wrongField ? 0 : 2))
        #expect(fake.popover == nil)
        #expect(try #require(body["editor_closed"] as? Bool))
    }

    @Test func aTextFieldRejectingChildrenCannotStrandTheChordEditor() async throws {
        let fake = ChordFake()
        fake.editorHasLeafTextField = true
        let result = await write(fake, ["bar": "5", "root": "C", "quality": "major"])
        let body = decode(result.message)
        #expect(body["state"] as? String == "A")
        #expect(try #require(body["editor_closed"] as? Bool))
        #expect(fake.popover == nil)
    }

    @Test func unrelatedTableCellCannotBlockChordDiscovery() async throws {
        let fake = ChordFake(existingAt: [5])
        let table = fake.b.element(fake.id()), row = fake.b.element(fake.id()), cell = fake.b.element(fake.id())
        fake.b.setAttribute(table, kAXRoleAttribute as String, kAXTableRole as String)
        fake.b.setAttribute(row, kAXRoleAttribute as String, kAXRowRole as String)
        fake.b.setAttribute(cell, kAXRoleAttribute as String, kAXCellRole as String)
        fake.b.setChildren(table, [row])
        fake.b.setChildren(row, [cell])
        fake.b.setChildren(fake.window, [table])
        fake.unreadableCell = cell

        let result = await AccessibilityChannel.defaultReadChords(runtime: fake.runtime(), sleep: { _ in })
        let body = decode(result.message)
        #expect(body["state"] as? String == "A")
        let chords = try #require(body["chords"] as? [[String: Any]])
        #expect(chords.map { $0["start_bar"] as? Int } == [5])
        #expect(!fake.shown)
    }

    @Test("read_chords lists groups with start bar and name and restores visibility")
    func readsChords() async throws {
        let fake = ChordFake(existingAt: [5, 9])
        let result = await AccessibilityChannel.defaultReadChords(runtime: fake.runtime(), sleep: { _ in })
        let body = decode(result.message)
        #expect(body["state"] as? String == "A")
        let chords = try #require(body["chords"] as? [[String: Any]])
        #expect(chords.map { $0["start_bar"] as? Int } == [5, 9])
        #expect(chords.map { $0["name"] as? String } == ["c major", "c major"])
        #expect(!fake.shown)
    }

    @Test("write_chord rejects malformed parameters before any route")
    func dispatcherValidation() async throws {
        let router = ChannelRouter()
        let cache = StateCache()
        for params: [String: Value] in [
            ["root": .string("C"), "quality": .string("major")],
            ["bar": .int(5), "root": .string("X"), "quality": .string("major")],
            ["bar": .int(5), "root": .string("C"), "quality": .string("dominant")],
            ["bar": .int(5), "root": .string("C"), "quality": .string("major"), "extensions": .array([.string("15")])],
            ["bar": .int(5), "root": .string("C"), "quality": .string("major"), "replace_existing": .string("yes")],
        ] {
            let result = await EditDispatcher.handle(command: "write_chord", params: params, router: router, cache: cache)
            #expect(try #require(result.isError))
        }
    }
}
