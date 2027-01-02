@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import Testing
@testable import LogicProMCP

// An entirely owned AX surface: real CF element comparisons, no live window list, Escape or script.
final class QuantizeSafetyFixture: @unchecked Sendable {
    let b = FakeAXRuntimeBuilder()
    var runtime: AXLogicProElements.Runtime!
    var gridsByRegion: [String] = []
    var blockRestore = false
    var missEmptyAggregateOnce = false
    var emptyAggregateUnavailable = false
    var helpMissesWhenEmpty = 0
    var showingMenu = false
    var popupNumber: Int? = 142035
    /// Window lists read after the press that do not show the menu yet.
    var listsBeforePopup = 0
    var popupPresses = 0
    var leafPresses = 0
    var cleanups = 0
    var popupValueReads = 0
    var buttonTitle = false
    var scrollTitle = false
    var siblingControls = false
    var regionOpen = true
    var quantizeOpen = true
    var stuck = false
    var extraPress: ((AXUIElement) -> Bool)?
    var onSection: (() -> Void)?
    var sectionPresses: [String] = []
    var onBefore: (() -> Void)?
    var onOpen: (() -> Void)?
    var onChoice: (() -> Void)?
    var onCleanup: (() -> Void)?
    var missNextWindowList = false
    var failingAttribute: (AXUIElement, String)?
    var failingChildren: AXUIElement?
    var choiceLands = true
    var pressReturns = true
    var cleanupActuallyCloses = true
    var cleanupOutcome: AccessibilityChannel.PluginPopupMenuCleanupOutcome = .noPopupObserved
    let app: AXUIElement
    let window: AXUIElement
    let content: AXUIElement
    let area: AXUIElement
    let header: AXUIElement
    let gridGroup: AXUIElement
    let algorithm: AXUIElement
    let value: AXUIElement
    let menu: AXUIElement
    let items: [AXUIElement]
    let regions: [AXUIElement]

    init(selected: Int = 1, grids: Int = 1, titles: [String] = ["Off", "1/8 Note", "1/16 Note"]) {
        let b = self.b
        app = b.element(109_400); window = b.element(109_401)
        content = b.element(109_402); area = b.element(109_403); header = b.element(109_404)
        gridGroup = b.element(109_405); algorithm = b.element(109_406); value = b.element(109_407)
        menu = b.element(109_408)
        items = titles.indices.map { b.element(109_610 + $0) }
        regions = (0..<3).map { b.element(109_420 + $0) }
        let rail = b.element(109_430)
        for (element, role) in [(app, kAXApplicationRole), (window, kAXWindowRole),
                                (content, kAXGroupRole), (area, "AXLayoutArea"),
                                (header, kAXLayoutItemRole), (rail, kAXGroupRole),
                                (gridGroup, kAXGroupRole), (algorithm, kAXButtonRole),
                                (value, kAXButtonRole), (menu, kAXMenuRole)] {
            b.setAttribute(element, kAXRoleAttribute as String, role as String)
        }
        b.setAttribute(app, kAXWindowsAttribute as String, [window])
        b.setAttribute(app, kAXMainWindowAttribute as String, window)
        b.setAttribute(window, kAXSubroleAttribute as String, "AXStandardWindow")
        b.setAttribute(window, kAXTitleAttribute as String, "Owned quantize fixture")
        b.setAttribute(content, kAXDescriptionAttribute as String, "Track Content")
        b.setAttribute(rail, kAXDescriptionAttribute as String, "Track Headers")
        b.setAttribute(header, kAXDescriptionAttribute as String, "1 track named Fixture")
        b.setAttribute(algorithm, "AXDescription", "Q-알고리즘, 클래식 퀀타이즈")
        b.setAttribute(value, "AXDescription", "퀀타이즈, Off")
        b.setAttribute(value, "AXValue", "")
        b.setAttribute(value, kAXEnabledAttribute as String, true)
        b.setAttribute(algorithm, kAXEnabledAttribute as String, true)
        frame(window, x: 0, y: 0, width: 1000, height: 800)
        frame(header, x: 10, y: 100, width: 150, height: 50)
        for (index, region) in regions.enumerated() {
            b.setAttribute(region, kAXRoleAttribute as String, kAXLayoutItemRole as String)
            b.setAttribute(region, kAXDescriptionAttribute as String, "MIDI fixture \(index)")
            b.setAttribute(region, kAXHelpAttribute as String, "Region, start at bar 1, end at bar 2")
            b.setAttribute(region, kAXSelectedAttribute as String, index < selected)
            frame(region, x: 200 + CGFloat(index) * 120, y: 100, width: 100, height: 40)
        }
        b.setAttribute(area, kAXSelectedChildrenAttribute as String, Array(regions.prefix(selected)))
        b.setChildren(rail, [header]); b.setChildren(area, regions); b.setChildren(content, [area])
        b.setChildren(app, [])
        var buttons = [algorithm]
        if grids > 0 { buttons.append(value) }
        if grids > 1 {
            let duplicate = b.element(109_440)
            b.setRole(duplicate, "AXButton")
            b.setAttribute(duplicate, "AXDescription", "퀀타이즈, 끔")
            buttons.append(duplicate)
        }
        b.setChildren(gridGroup, buttons)
        let inspector = b.element(109_550), list = b.element(109_551)
        b.setRole(inspector, "AXGroup"); b.setRole(list, "AXList")
        b.setAttribute(inspector, "AXDescription", "인스펙터")
        b.setChildren(window, [rail, content, inspector])
        b.setChildren(inspector, [list])
        for (id, label, name) in [(109_460, "리전", "MIDI 리전"), (109_470, "트랙", "Deluxe Classic")] {
            let group = b.element(id), header = b.element(id+1), title = b.element(id+2)
            let text = b.element(id+3), button = b.element(id+4)
            b.setRole(group, "AXGroup"); b.setRole(header, "AXGroup")
            b.setRole(title, "AXStaticText"); b.setRole(text, "AXStaticText"); b.setRole(button, "AXButton")
            b.setAttribute(title, "AXValue", label + ":"); b.setAttribute(text, "AXValue", name)
            b.setAttribute(button, "AXDescription", label); b.setAttribute(button, "AXIdentifier", "chevron.right")
            b.setAttribute(button, "AXValue", "축소됨")
            b.setChildren(header, [title, text, button]); b.setChildren(group, [header])
        }
        b.setChildren(list, [b.element(109_460), b.element(109_470)])
        for (id, desc) in [(109_480, "일반"), (109_481, "퀀타이즈"), (109_482, "Q-스윙, 50 %"),
                           (109_483, "더 보기"), (109_484, "세부사항")] {
            b.setRole(b.element(id), "AXButton")
            b.setAttribute(b.element(id), "AXDescription", desc)
        }
        drawSection()
        for (item, title) in zip(items, titles) {
            b.setAttribute(item, kAXRoleAttribute as String, kAXMenuItemRole as String)
            b.setAttribute(item, kAXTitleAttribute as String, title)
            b.setAttribute(item, "AXIdentifier", title)
            if title == titles.first { b.setAttribute(item, "AXMenuItemMarkChar", "✓") }
            b.setAttribute(item, kAXEnabledAttribute as String, true)
        }
        b.setChildren(menu, items)
        let ax = b.makeAXRuntime(
            appElement: app,
            attributeValueHandler: { [self] element, attribute in
                if missNextWindowList, attribute == "AXWindows", CFEqual(app, element) {
                    missNextWindowList = false
                    return .some(nil)
                }
                return nil
            },
            attributeValueResultHandler: { [self] element, attribute in
                if missEmptyAggregateOnce || emptyAggregateUnavailable, leafPresses == 3, CFEqual(element, area),
                   attribute == kAXSelectedChildrenAttribute as String,
                   regions.allSatisfy({ b.attributeValue($0, "AXSelected") as? Bool == false }) {
                    missEmptyAggregateOnce = false
                    return .failure(.init(raw: -25200))
                }
                if helpMissesWhenEmpty > 0, leafPresses == 3, CFEqual(element, regions[0]), attribute == kAXHelpAttribute as String,
                   regions.allSatisfy({ b.attributeValue($0, "AXSelected") as? Bool == false }) {
                    helpMissesWhenEmpty -= 1
                    return .failure(.init(raw: -25200))
                }
                if let (failed, name) = failingAttribute, CFEqual(failed, element), attribute == name {
                    return .failure(.init(raw: -25200))
                }
                if CFEqual(element, value), attribute == kAXDescriptionAttribute as String {
                    popupValueReads += 1
                    if popupValueReads == 1 { onBefore?() }
                }
                return nil
            },
            childrenResultHandler: { [self] element in
                if let failed = failingChildren, CFEqual(failed, element) { return .failure(.init(raw: -25200)) }
                return nil
            },
            setAttributeHandler: { [self] element, name, _ in
                guard name == "AXSelected", !gridsByRegion.isEmpty else { return false }
                var selected = regions.filter { b.attributeValue($0, "AXSelected") as? Bool == true }
                if let i = selected.firstIndex(where: { CFEqual($0, element) }) {
                    selected.remove(at: i)
                } else {
                    if blockRestore && leafPresses == 3 { return false }
                    selected.append(element)
                }
                select(selected)
                if selected.count == 1, let index = regions.firstIndex(where: { CFEqual($0, selected[0]) }) {
                    let grid = gridsByRegion[index]
                    b.setAttribute(value, "AXDescription", "퀀타이즈, " + grid)
                    for item in items {
                        let marked = b.attributeValue(item, "AXTitle") as? String == grid
                        b.setAttribute(item, "AXMenuItemMarkChar", marked ? "✓" : "")
                    }
                }
                return true
            },
            performActionHandler: { [self] element, action in
                guard action == kAXPressAction as String else { Issue.record("unexpected AX action"); return false }
                if extraPress?(element) == true { return true }
                if CFEqual(element, b.element(109_464)) || CFEqual(element, b.element(109_481)) {
                    let region = CFEqual(element, b.element(109_464))
                    sectionPresses.append(region ? "region" : "quantize")
                    if region { if !stuck || !regionOpen { regionOpen.toggle() } }
                    else { quantizeOpen.toggle() }
                    drawSection()
                    onSection?()
                    return true
                }
                if CFEqual(element, value) {
                    popupPresses += 1; showingMenu = true; b.setChildren(app, [menu]); onOpen?()
                } else if items.contains(where: { CFEqual($0, element) }) {
                    leafPresses += 1
                    if choiceLands, let title = b.attributeValue(element, kAXTitleAttribute as String) {
                        b.setAttribute(value, "AXDescription", "퀀타이즈, \(title)")
                        if !gridsByRegion.isEmpty {
                            for i in regions.indices where b.attributeValue(regions[i], "AXSelected") as? Bool == true {
                                gridsByRegion[i] = String(describing: title)
                            }
                        }
                    }
                    showingMenu = false; b.setChildren(app, []); onChoice?()
                } else { Issue.record("unexpected AX target") }
                return pressReturns
            }
        )
        runtime = .init(logicProPID: { 4242 }, ax: ax,
                        executeAppleScript: { _ in Issue.record("no live script"); return .error("owned") },
                        onScreenWindowList: { [self] in
                            guard let popupNumber, showingMenu else { return [] }
                            if listsBeforePopup > 0 { listsBeforePopup -= 1; return [] }
                            return [[kCGWindowOwnerPID as String: 4242, kCGWindowNumber as String: popupNumber,
                                     kCGWindowLayer as String: 101]]
                        }, postPopupMenuEscape: { Issue.record("no live Escape") },
                        focusedApplicationPID: { 4242 })
    }
    func frame(_ element: AXUIElement, x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) {
        var point = CGPoint(x: x, y: y), size = CGSize(width: width, height: height)
        b.setAttribute(element, kAXPositionAttribute as String, AXValueCreate(.cgPoint, &point)!)
        b.setAttribute(element, kAXSizeAttribute as String, AXValueCreate(.cgSize, &size)!)
    }
    func select(_ selected: [AXUIElement]) {
        for region in regions { b.setAttribute(region, kAXSelectedAttribute as String, selected.contains { CFEqual($0, region) }) }
        b.setAttribute(area, kAXSelectedChildrenAttribute as String, selected)
    }
    func drawSection() {
        var children = [b.element(109_462), b.element(109_463), b.element(109_464)]
        if buttonTitle {
            let title = b.element(109_462)
            b.setRole(title, "AXButton")
            b.setAttribute(title, "AXDescription", "Region, MIDI 리전")
            b.setAttribute(title, "AXValue", regionOpen ? "Expanded" : "Collapsed")
            b.setAttribute(b.element(109_464), "AXDescription", "Region")
            children = [title, b.element(109_464)]
        }
        b.setAttribute(b.element(109_464), "AXValue", regionOpen ? "확장됨" : "축소됨")
        b.setAttribute(b.element(109_481), "AXValue", quantizeOpen ? "확장됨" : "축소됨")
        if regionOpen {
            children += [b.element(109_480), b.element(109_481)]
            if quantizeOpen { children += [gridGroup, b.element(109_482)] }
            children += [b.element(109_483), b.element(109_484)]
        }
        if scrollTitle {
            let scroll = b.element(109_552), title = children.removeFirst()
            b.setRole(scroll, "AXScrollArea")
            if siblingControls {
                let track = b.element(109_553)
                b.setRole(track, "AXButton")
                b.setAttribute(track, "AXDescription", "Track, Deluxe Classic")
                b.setChildren(title, [children.removeFirst()])
                let trackDisclosure = b.element(109_555)
                b.setRole(trackDisclosure, "AXButton")
                b.setAttribute(trackDisclosure, "AXDescription", "Track")
                b.setChildren(track, [trackDisclosure])
                let other = b.element(109_554)
                b.setRole(other, "AXButton")
                b.setAttribute(other, "AXDescription", "Quantize")
                b.setChildren(scroll, [title] + children + [track, other])
            } else {
                b.setChildren(title, children)
                b.setChildren(scroll, [title])
            }
            children = [scroll]
        }
        b.setChildren(b.element(109_461), children)
    }
    var currentValue: String? {
        (b.attributeValue(value, "AXDescription") as? String)?.components(separatedBy: ", ").last
    }
    static func batch() -> QuantizeSafetyFixture {
        let f = QuantizeSafetyFixture(selected: 3, titles: ["Off", "1/4 Note", "1/8 Note", "1/16 Note"])
        f.gridsByRegion = ["1/4 Note", "1/8 Note", "Off"]
        for (i, region) in f.regions.enumerated() {
            f.b.setAttribute(region, "AXHelp", "Region starts at \(i + 1) bars and ends at \(i + 2) bars, MIDI region.")
        }
        return f
    }

    func run(grid: String = "1/16") async -> ChannelResult {
        await AccessibilityChannel.quantizeSelectedRegions(
            params: ["value": grid], runtime: runtime, timing: .immediate,
            popupCleaner: { [self] _ in
                cleanups += 1; onCleanup?()
                if cleanupOutcome.isClean, cleanupActuallyCloses { showingMenu = false; b.setChildren(app, []) }
                return cleanupOutcome
            }, escape: { _ in Issue.record("unexpected escape") })
    }
}

private func expectQuantizeRefusal(_ result: ChannelResult, written: Bool, reason: String? = nil) throws {
    #expect(!result.isSuccess, "\(result.message)")
    let object = try #require(sharedJSONObject(result.message))
    #expect(object["state"] as? String == "C")
    let attempted = try #require(object["write_attempted"] as? Bool)
    if written { #expect(attempted) } else { #expect(!attempted) }
    if let reason { #expect(object["quantize_refusal"] as? String == reason) }
}

@Suite("#1094 retained quantize target and fail-closed census")
struct Issue1094QuantizeSafetyRegressionTests {
    @Test(arguments: ["flat", "nested", "siblings"]) func regionTitleButtonIsNotTheDisclosure(layout: String) async {
        let f = QuantizeSafetyFixture()
        f.scrollTitle = layout != "flat"
        f.siblingControls = layout == "siblings"
        f.buttonTitle = true
        f.regionOpen = false
        f.drawSection()
        let result = await f.run()
        #expect(result.isSuccess)
        #expect(f.sectionPresses == ["region", "region"])
        #expect(f.leafPresses == 1)
    }

    @Test(arguments: ["both", "region", "quantize", "malformed", "changed", "disabled", "stuck"])
    func foldedInspectorRestoresOnlyOpenedSectionsInReverseOrder(_ fault: String) async throws {
        let f = QuantizeSafetyFixture()
        f.regionOpen = fault == "quantize"
        f.quantizeOpen = !["both", "malformed", "disabled", "quantize"].contains(fault)
        f.stuck = fault == "stuck"
        f.drawSection()
        f.b.setAttribute(f.value, "AXDescription", "퀀타이즈, 끔")
        f.b.setAttribute(f.items[0], "AXTitle", "끔")
        f.b.setAttribute(f.items[0], "AXIdentifier", "끔")
        if fault == "malformed" { f.b.setAttribute(f.value, "AXDescription", "퀀타이즈, ") }
        if fault == "disabled" { f.b.setAttribute(f.items[2], "AXEnabled", false) }
        if fault == "changed" { f.onSection = { [unowned f] in f.select([f.regions[1]]) } }
        let result = await f.run()
        let body = try #require(sharedJSONObject(result.message))
        let expected = fault == "quantize" ? ["quantize", "quantize"]
            : ["both", "malformed", "disabled"].contains(fault) ? ["region", "quantize", "quantize", "region"] : ["region", "region"]
        #expect(f.sectionPresses == expected)
        let succeeded = ["both", "region", "quantize"].contains(fault)
        #expect(result.isSuccess == succeeded)
        // Each section that was opened is reported by its own name.
        let restored = try #require(body[fault == "quantize" ? "quantize_section_restored" : "region_inspector_restored"] as? Bool)
        do {
            let held = restored == (fault != "stuck")
            #expect(held)
        }
        #expect(f.leafPresses == (succeeded || fault == "stuck" ? 1 : 0))
        if succeeded { #expect(body["before"] as? String == "끔") }
    }

    @Test(arguments: ["heading", "inspector", "button", "separator", "empty"])
    func wrongRegionOrGridCannotPressAnything(_ fault: String) async throws {
        let f = QuantizeSafetyFixture()
        switch fault {
        case "heading": f.b.setAttribute(f.b.element(109_462), "AXValue", "트랙:")
        case "inspector": f.b.setAttribute(f.b.element(109_550), "AXDescription", "믹서")
        case "button": f.b.setAttribute(f.b.element(109_464), "AXDescription", "트랙")
        case "separator": f.b.setAttribute(f.value, "AXDescription", "퀀타이즈: 끔")
        default: f.b.setAttribute(f.value, "AXDescription", "퀀타이즈, ")
        }
        let result = await f.run()
        #expect(!result.isSuccess)
        #expect(f.b.allActionCalls.isEmpty)
    }

    @Test func popupMenuAliasesAreNotArrangementCensusNodes() async throws {
        let f = QuantizeSafetyFixture()
        f.b.setChildren(f.menu, [f.items[0], f.items[0], f.items[1], f.items[2]])
        let result = await f.run()
        #expect(result.isSuccess, "\(result.message)")
        #expect(f.popupPresses == 1)
        #expect(f.leafPresses == 1)
        #expect(f.currentValue == "1/16 Note")
    }
    @Test func unreadSelectionAfterOpeningKeepsTheConcreteReadFailure() async throws {
        let f = QuantizeSafetyFixture()
        f.onOpen = { f.failingAttribute = (f.regions[1], kAXSelectedAttribute as String) }
        let result = await f.run()
        try expectQuantizeRefusal(result, written: true, reason: "target_changed")
        let object = try #require(sharedJSONObject(result.message))
        #expect(object["read_stage"] as? String == "region_selected")
        #expect(object["read_status"] as? String == "-25200")
        #expect(f.leafPresses == 0)
    }
    @Test func disjointTrackAreasRequireEachExactSelectionAggregate() async throws {
        let f = QuantizeSafetyFixture()
        let second = f.b.element(109_453)
        f.b.setAttribute(second, kAXRoleAttribute as String, "AXLayoutArea")
        f.b.setChildren(f.area, Array(f.regions.prefix(2)))
        f.b.setChildren(second, [f.regions[2]])
        f.b.setAttribute(second, kAXSelectedChildrenAttribute as String, [AXUIElement]())
        f.b.setChildren(f.content, [f.area, second])
        let result = await f.run()
        #expect(result.isSuccess, "\(result.message)")
        #expect(f.popupPresses == 1)
        #expect(f.leafPresses == 1)
    }
    @Test func anOfftreeSelectionInAnyTrackAreaRefusesBeforeOpening() async throws {
        let f = QuantizeSafetyFixture()
        let second = f.b.element(109_453)
        f.b.setAttribute(second, kAXRoleAttribute as String, "AXLayoutArea")
        f.b.setChildren(second, [])
        f.b.setAttribute(second, kAXSelectedChildrenAttribute as String, [f.b.element(109_454)])
        f.b.setChildren(f.content, [f.area, second])
        let result = await f.run()
        try expectQuantizeRefusal(result, written: false, reason: "selection_children_unavailable")
        #expect(f.popupPresses == 0)
        #expect(f.leafPresses == 0)
    }
    @Test func nestedTrackAreasUseTheOwningArrangementSelectionAggregate() async throws {
        let f = QuantizeSafetyFixture()
        let trackArea = f.b.element(109_451)
        f.b.setAttribute(trackArea, kAXRoleAttribute as String, "AXLayoutArea")
        f.b.setChildren(trackArea, f.regions)
        f.b.setChildren(f.area, [trackArea])
        let result = await f.run()
        #expect(result.isSuccess, "\(result.message)")
        #expect(f.popupPresses == 1)
        #expect(f.leafPresses == 1)
        #expect(f.currentValue == "1/16 Note")
    }
    @Test func replacingANestedTrackAreaStopsTheGridLeaf() async throws {
        let f = QuantizeSafetyFixture()
        let trackArea = f.b.element(109_451)
        let replacement = f.b.element(109_452)
        for area in [trackArea, replacement] {
            f.b.setAttribute(area, kAXRoleAttribute as String, "AXLayoutArea")
            f.b.setChildren(area, f.regions)
        }
        f.b.setChildren(f.area, [trackArea])
        f.onOpen = { f.b.setChildren(f.area, [replacement]) }
        let result = await f.run()
        try expectQuantizeRefusal(result, written: true, reason: "target_changed")
        #expect(f.popupPresses == 1)
        #expect(f.leafPresses == 0)
        #expect(f.currentValue == "Off")
    }
    @Test(arguments: [0, 2])
    func selectionAreaRefusalReportsObservedCandidateCount(_ count: Int) async throws {
        let f = QuantizeSafetyFixture()
        if count == 0 {
            f.b.setChildren(f.content, f.regions)
        } else {
            let extra = f.b.element(109_450)
            f.b.setAttribute(extra, kAXRoleAttribute as String, "AXLayoutArea")
            f.b.setChildren(extra, [])
            f.b.setChildren(f.content, [f.area, extra])
        }
        let result = await f.run()
        try expectQuantizeRefusal(result, written: false)
        let object = try #require(sharedJSONObject(result.message))
        #expect(object["read_stage"] as? String == (count == 0 ? "selection_area" : "selected_children"))
        #expect(object["read_status"] as? String == (count == 0 ? "candidate_count_0" : "malformed_or_absent"))
        #expect(f.popupPresses == 0)
        #expect(f.leafPresses == 0)
    }
    @Test func unreadBeforeRefusesWithoutOpening() async throws {
        let f = QuantizeSafetyFixture(); f.failingAttribute = (f.value, kAXDescriptionAttribute as String)
        let result = await f.run()
        #expect(f.popupPresses == 0); #expect(f.leafPresses == 0); #expect(f.currentValue == "Off")
        try expectQuantizeRefusal(result, written: false)
    }
    @Test(arguments: ["absent", "malformed", "unread", "offtree", "disagrees"])
    func incompleteSelectedChildrenCannotAuthorizeQuantize(_ kind: String) async throws {
        let f = QuantizeSafetyFixture()
        switch kind {
        case "absent": f.b.setAttribute(f.area, kAXSelectedChildrenAttribute as String, NSNull())
        case "malformed": f.b.setAttribute(f.area, kAXSelectedChildrenAttribute as String, "one")
        case "unread": f.failingAttribute = (f.area, kAXSelectedChildrenAttribute as String)
        case "offtree": f.b.setAttribute(f.area, kAXSelectedChildrenAttribute as String, [f.b.element(109_499)])
        default: f.b.setAttribute(f.area, kAXSelectedChildrenAttribute as String, [])
        }
        let result = await f.run()
        #expect(f.popupPresses == 0); #expect(f.leafPresses == 0); #expect(f.currentValue == "Off")
        try expectQuantizeRefusal(result, written: false)
    }
    @Test(arguments: ["children", "selected", "help", "frame", "outside"])
    func partialOrUnreadRegionCensusCannotAuthorizeQuantize(_ kind: String) async throws {
        let f = QuantizeSafetyFixture()
        switch kind {
        case "children": f.failingChildren = f.area
        case "selected": f.failingAttribute = (f.regions[1], kAXSelectedAttribute as String)
        case "help": f.failingAttribute = (f.regions[1], kAXHelpAttribute as String)
        case "frame": f.failingAttribute = (f.header, kAXPositionAttribute as String)
        default: f.frame(f.regions[1], x: 2000, y: 100, width: 100, height: 40)
        }
        let result = await f.run()
        if ["frame", "outside"].contains(kind) {
            #expect(sharedJSONObject(result.message)?["state"] as? String == "A")
            #expect(f.leafPresses == 1)
            return
        }
        #expect(f.popupPresses == 0); #expect(f.leafPresses == 0); #expect(f.currentValue == "Off")
        try expectQuantizeRefusal(result, written: false)
    }

    @Test(arguments: [1, 2])
    func everySelectedRegionMustIntersectWindow(count: Int) async throws {
        let f = QuantizeSafetyFixture(selected: count)
        f.frame(f.regions[count - 1], x: 1200, y: 100, width: 100, height: 40)
        let result = await f.run()
        try expectQuantizeRefusal(result, written: false, reason: "selected_region_out_of_view")
        #expect(sharedJSONObject(result.message)?["error"] as? String == "unsupported_state")
        #expect(f.b.allActionCalls.isEmpty)
    }

    @Test func selectedRegionLeavingViewWhileMenuOpensStopsTheChoice() async throws {
        let f = QuantizeSafetyFixture()
        f.onOpen = { f.frame(f.regions[0], x: 1100, y: 100, width: 50, height: 20) }
        let result = await f.run()
        try expectQuantizeRefusal(result, written: true, reason: "target_changed")
        #expect(f.leafPresses == 0)
    }

    @Test func selectedRegionCanExtendPastWindow() async {
        let f = QuantizeSafetyFixture()
        f.frame(f.regions[0], x: 950, y: 100, width: 2000, height: 40)
        let result = await f.run()
        #expect(result.isSuccess)
        #expect(f.leafPresses == 1)
    }

    @Test(arguments: ["before", "open", "choice", "cleanup"])
    func sameCountSelectionReplacementNeverCertifiesOriginalTarget(_ stage: String) async throws {
        let f = QuantizeSafetyFixture()
        let drift = { f.select([f.regions[1]]) }
        switch stage {
        case "before": f.onBefore = drift
        case "open": f.onOpen = drift
        case "choice": f.onChoice = drift
        default: f.onCleanup = drift
        }
        let result = await f.run()
        #expect(f.popupPresses == (stage == "before" ? 0 : 1))
        #expect(f.leafPresses == (["before", "open"].contains(stage) ? 0 : 1))
        #expect(f.currentValue == (["before", "open"].contains(stage) ? "Off" : "1/16 Note"))
        try expectQuantizeRefusal(result, written: stage != "before", reason: "target_changed")
    }
    @Test(arguments: ["disabled", "absent", "malformed", "unread"])
    func disabledOrUnreadGridItemNeverPressed(_ kind: String) async throws {
        let f = QuantizeSafetyFixture(); let item = f.items[2]
        if kind == "unread" { f.failingAttribute = (item, kAXEnabledAttribute as String) }
        else if kind == "disabled" { f.b.setAttribute(item, kAXEnabledAttribute as String, false) }
        else if kind == "absent" { f.b.setAttribute(item, kAXEnabledAttribute as String, NSNull()) }
        else { f.b.setAttribute(item, kAXEnabledAttribute as String, "true") }
        let result = await f.run()
        #expect(f.popupPresses == 1); #expect(f.leafPresses == 0); #expect(f.currentValue == "Off"); #expect(f.cleanups == 1)
        try expectQuantizeRefusal(result, written: true)
    }
    @Test(arguments: ["grid", "menu", "item_role", "item_title"])
    func unreadGridOrMenuCensusNeverCertifiesUniqueChoice(_ kind: String) async throws {
        let f = QuantizeSafetyFixture()
        if kind == "grid" { f.failingChildren = f.gridGroup }
        else { f.onOpen = {
            if kind == "menu" { f.failingChildren = f.menu }
            else { f.failingAttribute = (f.items[0], kind == "item_role" ? kAXRoleAttribute as String : kAXTitleAttribute as String) }
        } }
        let result = await f.run()
        #expect(f.popupPresses == (kind == "grid" ? 0 : 1)); #expect(f.leafPresses == 0); #expect(f.currentValue == "Off")
        try expectQuantizeRefusal(result, written: kind != "grid")
    }
    @Test(arguments: ["unread", "still_open"])
    func dirtyPopupCleanupCannotReturnA(_ kind: String) async throws {
        let f = QuantizeSafetyFixture()
        f.cleanupOutcome = kind == "unread" ? .popupCountUnavailable : .couldNotDismiss(initialPopupCount: 1, remainingPopupCount: 1)
        let result = await f.run()
        #expect(f.popupPresses == 1); #expect(f.leafPresses == 1); #expect(f.currentValue == "1/16 Note")
        try expectQuantizeRefusal(result, written: true, reason: "popup_cleanup_unconfirmed")
    }
    @Test(arguments: ["grid", "window"])
    func gridOrWindowReplacementCannotReturnA(_ kind: String) async throws {
        let f = QuantizeSafetyFixture()
        f.onChoice = {
            if kind == "grid" { f.b.setChildren(f.gridGroup, []) }
            else {
                let replacement = f.b.element(109_498)
                f.b.setAttribute(f.app, kAXWindowsAttribute as String, [replacement])
                f.b.setAttribute(f.app, kAXMainWindowAttribute as String, replacement)
            }
        }
        let result = await f.run()
        #expect(f.popupPresses == 1); #expect(f.leafPresses == 1); #expect(f.currentValue == "1/16 Note")
        try expectQuantizeRefusal(result, written: true, reason: "target_changed")
    }
    @Test func aCleanReportWithTheOwnedAXMenuStillOpenCannotReturnA() async throws {
        let f = QuantizeSafetyFixture(); f.cleanupActuallyCloses = false
        f.onChoice = { f.b.setChildren(f.app, [f.menu]) }
        let result = await f.run()
        #expect(f.popupPresses == 1); #expect(f.leafPresses == 1); #expect(f.currentValue == "1/16 Note")
        try expectQuantizeRefusal(result, written: true, reason: "popup_cleanup_unconfirmed")
    }
    @Test func preexistingCGPopupWithoutAXMenuBlocksThePress() async throws {
        let f = QuantizeSafetyFixture()
        f.showingMenu = true
        let result = await f.run()
        try expectQuantizeRefusal(result, written: false, reason: "preexisting_or_unread_popup")
        #expect(f.b.allActionCalls.isEmpty)
        #expect(f.cleanups == 0)
    }

    @Test func preexistingMenuIsNotOpenedOrCleaned() async throws {
        let f = QuantizeSafetyFixture(); f.b.setChildren(f.app, [f.menu])
        let result = await f.run()
        #expect(f.popupPresses == 0); #expect(f.leafPresses == 0); #expect(f.cleanups == 0); #expect(f.currentValue == "Off")
        try expectQuantizeRefusal(result, written: false)
    }
    @Test func incompleteBatchRefusesBeforeSelectionChanges() async throws {
        let f = QuantizeSafetyFixture(selected: 2)
        let result = await f.run()
        try expectQuantizeRefusal(result, written: false, reason: "selection_incomplete")
        #expect(f.b.allActionCalls.isEmpty)
    }

    @Test func batchWithoutAGridWriteReturnsCAndRestoresSelection() async throws {
        let f = QuantizeSafetyFixture.batch()
        f.b.setAttribute(f.value, "AXEnabled", false)
        let result = await f.run()
        try expectQuantizeRefusal(result, written: false)
        let obj = try #require(sharedJSONObject(result.message))
        #expect(obj["region_selection"] as? String == "restored")
        #expect(f.popupPresses == 0)
    }

    @Test func batchDeadlineAfterOneChoiceRestoresWithoutOpeningAnotherMenu() async throws {
        let f = QuantizeSafetyFixture.batch()
        let expired = SagaAbandonFlag()
        let context = OperationTraceContext(mutationGateAcquired: true,
            menuChoiceRefusal: { _, _ in expired.value ? .operationTimeout : nil })
        f.onChoice = { expired.set(true) }
        let result = await OperationTraceContext.$current.withValue(context) { await f.run() }
        let obj = try #require(sharedJSONObject(result.message))
        #expect(obj["state"] as? String == "B")
        #expect(obj["region_selection"] as? String == "restored")
        #expect(f.popupPresses == 1)
    }

    @Test(arguments: [false, true]) func batchRestoresEvenWhenEmptyAggregateIsUnavailable(_ persistent: Bool) async throws {
        let f = QuantizeSafetyFixture.batch()
        f.missEmptyAggregateOnce = true
        f.emptyAggregateUnavailable = persistent
        let second = f.b.element(109_455)
        f.b.setRole(second, "AXLayoutItem")
        f.b.setAttribute(second, "AXDescription", "2 track named Second")
        f.frame(second, x: 10, y: 150, width: 150, height: 50)
        f.frame(f.regions[2], x: 440, y: 150, width: 100, height: 40)
        f.b.setChildren(f.b.element(109_430), [f.header, second])
        let result = await f.run()
        let obj = try #require(sharedJSONObject(result.message))
        let rows = try #require(obj["regions"] as? [[String: Any]])
        #expect(rows.compactMap { $0["track"] as? Int } == [0, 0, 1])
        #expect(!f.missEmptyAggregateOnce)
        #expect(f.leafPresses == 3)
        #expect(obj["state"] as? String == "A")
        #expect(obj["region_selection"] as? String == "restored")
        #expect(f.regions.allSatisfy { f.b.attributeValue($0, "AXSelected") as? Bool == true })
    }

    /// Logic draws the last region anew after its grid changed. One reading that failed then left every region unselected.
    @Test func batchRestoresWhenARegionReadsLateAfterTheLastGrid() async throws {
        let f = QuantizeSafetyFixture.batch()
        f.helpMissesWhenEmpty = 2
        let obj = try #require(sharedJSONObject(await f.run().message))
        #expect(f.helpMissesWhenEmpty == 0)
        #expect(obj["state"] as? String == "A")
        #expect(obj["region_selection"] as? String == "restored")
        #expect(f.regions.allSatisfy { f.b.attributeValue($0, "AXSelected") as? Bool == true })
    }

    @Test(arguments: ["all", "already", "second", "restore"])
    func batchReadsEachGridAndRestoresSelection(_ mode: String) async throws {
        let f = QuantizeSafetyFixture.batch()
        if mode == "already" { f.gridsByRegion[1] = "1/16 Note" }
        if mode == "second" { f.onOpen = { f.choiceLands = f.popupPresses != 2 } }
        f.blockRestore = mode == "restore"
        let before = f.gridsByRegion
        let result = await f.run()
        let obj = try #require(sharedJSONObject(result.message))
        let rows = try #require(obj["regions"] as? [[String: Any]])
        try #require(rows.count == 3)
        #expect(obj["state"] as? String == (["second", "restore"].contains(mode) ? "B" : "A"))
        #expect(obj["region_selection"] as? String == (mode == "restore" ? "not_restored" : "restored"))
        let stopped = obj["region_selection_stopped_at"] as? String
        if mode == "restore" { #expect(stopped != nil) } else { #expect(stopped == nil) }
        #expect(obj["quantize_popup_window"] as? Int == f.popupNumber)
        if mode == "second" {
            #expect(rows[1]["error"] as? String == "grid_readback_mismatch")
            let skipped = try #require(rows[2]["not_attempted"] as? Bool)
            #expect(skipped)
            #expect(f.gridsByRegion == ["1/16 Note", "1/8 Note", "Off"])
        } else {
            #expect(rows.compactMap { $0["before"] as? String } == before)
            #expect(rows.compactMap { $0["after"] as? String } == Array(repeating: "1/16 Note", count: 3))
            do {
                let held = rows.compactMap { $0["changed"] as? Bool } == [true, mode != "already", true]
                #expect(held)
            }
        }
        #expect(f.leafPresses == (["second", "already"].contains(mode) ? 2 : 3))
    }

    @Test(arguments: ["window", "focus", "section", "alias"])
    func detachedPopupRootsAndAliases(_ location: String) async throws {
        let f = QuantizeSafetyFixture()
        let root = location == "section" ? f.b.element(109_460) : f.window
        let original = f.runtime.ax.children(root)
        f.onOpen = {
            if location != "alias" { f.b.setChildren(f.app, []) }
            if location == "focus" || location == "alias" {
                f.b.setAttribute(f.app, "AXFocusedUIElement", f.items[0])
            } else {
                f.b.setChildren(root, original + [f.menu])
            }
        }
        f.onChoice = {
            f.b.setChildren(root, original)
            f.b.setAttribute(f.app, "AXFocusedUIElement", f.value)
        }
        let result = await f.run()
        #expect(result.isSuccess, "\(result.message)")
        #expect(f.leafPresses == 1)
    }

    @Test
    func deadlineDuringPopupOpenRetainsOnlyCleanup() async throws {
        let f = QuantizeSafetyFixture()
        let expired = SagaAbandonFlag()
        let reserved = SagaAbandonFlag()
        let context = OperationTraceContext(
            mutationGateAcquired: true,
            menuChoiceRefusal: { _, _ in expired.value ? .operationTimeout : nil },
            reserveMenuCleanup: { reserved.set(true) })
        f.onOpen = {
            #expect(reserved.value)
            expired.set(true)
        }
        f.onCleanup = { #expect(OperationTraceContext.dismissingOwnedMenu) }
        let result = await OperationTraceContext.$current.withValue(context) { await f.run() }
        let body = try #require(sharedJSONObject(result.message))
        #expect(body["error"] as? String == "operation_timeout")
        #expect(f.cleanups == 1)
        #expect(f.leafPresses == 0)
        #expect(f.currentValue == "Off")
        #expect(f.runtime.ax.children(f.app).isEmpty)
    }

    /// Read on Logic 13.0.1 with the Event List open: eight cells of its table answer AXChildren with -25200.
    @Test(arguments: [kAXTableRole as String, kAXOutlineRole as String, kAXGroupRole as String])
    func anUnreadableCellInATableIsNotTheArrangement(_ role: String) async throws {
        let f = QuantizeSafetyFixture()
        let list = f.b.element(109_700), row = f.b.element(109_701), cell = f.b.element(109_702)
        for (element, name) in [(list, role), (row, kAXRowRole as String), (cell, kAXCellRole as String)] {
            f.b.setRole(element, name)
        }
        f.b.setChildren(list, [row]); f.b.setChildren(row, [cell])
        f.b.setChildren(f.window, f.runtime.ax.children(f.window) + [list])
        f.failingChildren = cell
        let result = await f.run()
        // Anywhere else an element that does not read still stops the command.
        let ours = role != kAXGroupRole as String
        if ours { #expect(result.isSuccess, "\(result.message)") } else { #expect(!result.isSuccess, "\(result.message)") }
        #expect(f.leafPresses == (role != kAXGroupRole as String ? 1 : 0))
    }

    /// The server slept from before the menu appeared until after the deadline: the loop has ended,
    /// the menu stands open. It is ours and it is closed.
    @Test func aMenuThatAppearsDuringTheLastPauseIsClosed() async throws {
        let f = QuantizeSafetyFixture()
        let expired = SagaAbandonFlag()
        let context = OperationTraceContext(mutationGateAcquired: true,
            menuChoiceRefusal: { _, _ in expired.value ? .operationTimeout : nil }, reserveMenuCleanup: {})
        f.listsBeforePopup = 1
        f.onOpen = { expired.set(true) }
        let result = await OperationTraceContext.$current.withValue(context) { await f.run() }
        let body = try #require(sharedJSONObject(result.message))
        #expect(body["error"] as? String == "operation_timeout")
        #expect(body["quantize_popup_window"] as? Int == 142035)
        #expect(f.cleanups == 1)
        #expect(f.leafPresses == 0)
        #expect(f.runtime.ax.children(f.app).isEmpty)
    }

    /// Read on Logic 13.0.1 (7801.111.1), en-US, 2026-12-28: item 1 has the title "" and no identifier.
    @Test(arguments: ["separator", "enabled", "identified"])
    func onlyADisabledItemWithoutANameIsASeparator(_ kind: String) async throws {
        let f = QuantizeSafetyFixture(titles: ["Off", "", "1/8 Note", "1/16 Note"])
        f.b.removeAttribute(f.items[1], "AXIdentifier")
        f.b.setAttribute(f.items[1], kAXEnabledAttribute as String, kind == "enabled")
        if kind == "identified" { f.b.setAttribute(f.items[1], "AXIdentifier", "1/32 Note") }
        let result = await f.run()
        let ours = kind == "separator"
        if ours { #expect(result.isSuccess, "\(result.message)") } else { #expect(!result.isSuccess, "\(result.message)") }
        #expect(f.leafPresses == (kind == "separator" ? 1 : 0))
        #expect(f.currentValue == (kind == "separator" ? "1/16 Note" : "Off"))
    }

    /// Read on Logic 13.0.1 (7801.111.1), ko-KR and ja-JP, 2026-12-30: the command after the grids is translated and its
    /// identifier is not.
    @Test(arguments: ["Make Groove Template", "1/32 Note", "marked"])
    func aTranslatedCommandAfterTheGridsIsNoGrid(_ kind: String) async throws {
        let f = QuantizeSafetyFixture(titles: ["Off", "1/8 Note", "1/16 Note", "그루브 템플릿 만들기"])
        f.b.setAttribute(f.items[3], "AXIdentifier", kind == "marked" ? "Make Groove Template" : kind)
        if kind == "marked" { f.b.setAttribute(f.items[3], "AXMenuItemMarkChar", "✓") }
        let result = await f.run(), plain = kind == "Make Groove Template"
        if plain { #expect(result.isSuccess, "\(result.message)") } else { #expect(!result.isSuccess, "\(result.message)") }
        #expect(f.leafPresses == (plain ? 1 : 0))
        #expect(f.currentValue == (plain ? "1/16 Note" : "Off"))
    }

    @Test(arguments: ["missing", "identifier", "mark"])
    func detachedMenuRequiresWindowAndConsistentItems(_ fault: String) async throws {
        let f = QuantizeSafetyFixture()
        switch fault {
        case "missing": f.popupNumber = nil
        case "identifier": f.b.setAttribute(f.items[2], "AXIdentifier", "1/8 Note")
        default: f.b.setAttribute(f.items[1], "AXMenuItemMarkChar", "✓")
        }
        let result = await f.run()
        #expect(!result.isSuccess)
        #expect(f.leafPresses == 0)
        if fault != "missing" { #expect(f.runtime.ax.children(f.app).isEmpty) }
        if fault == "identifier" {
            let status = try #require(sharedJSONObject(result.message)?["read_status"] as? String)
            #expect(status.contains("index=2"))
            #expect(status.contains("AXMenuItem"))
            #expect(status.contains("1/16 Note"))
            #expect(status.contains("1/8 Note"))
        }
    }

    // French Logic 13.0 (7801), read 2026-12-25: only the twelve Swing items keep a no-break space in their identifier.
    @Test(arguments: [("1/4", 3), ("1/4T", 9)])
    func measuredFrenchPopup(_ choice: (grid: String, index: Int)) async throws {
        let titles = ["Désactivé", "1/1 Note", "1/2 Note", "1/4 Note", "1/8 Note", "1/16 Note", "1/32 Note", "1/64 Note",
                      "Triolet 1/2 (1/3)", "Triolet 1/4 (1/6)", "Triolet 1/8 (1/12)", "Triolet 1/16 (1/24)",
                      "Swing A 1/16", "Swing F 1/8", "Quintolet de noire", "Triolets 1/16 et 1/16"]
        let f = QuantizeSafetyFixture(titles: titles)
        for (item, title) in zip(f.items, titles) where title.hasPrefix("Swing") {
            f.b.setAttribute(item, "AXIdentifier", title.replacingOccurrences(of: " 1/", with: "\u{A0}1/"))
        }
        f.b.setAttribute(f.value, "AXDescription", "퀀타이즈, Désactivé")
        let result = await f.run(grid: choice.grid)
        #expect(result.isSuccess, "\(result.message)")
        #expect(f.currentValue == titles[choice.index])
    }

    // Korean Logic 13.0.1, quantize-popup-ko.log. Grid button has no AXMenu child.
    @Test(arguments: ["1/1", "1/2", "1/4", "1/8", "1/16", "1/32", "1/64", "1/4T", "1/8T", "1/16T"])
    func measuredKoreanPopup(_ grid: String) async throws {
        let titles = [
            "끔", "온음표", "2분음표",
            "4분음표", "8분음표", "16분음표",
            "32분음표", "64분음표", "셋잇단 2분음표(1/3)",
            "셋잇단 4분음표(1/6)", "셋잇단 8분음표(1/12)", "셋잇단 16분음표(1/24)",
            "셋잇단 32분음표(1/48)", "셋잇단 64분음표(1/96)", "셋잇단 128분음표(1/192)",
            "1/16 스윙 A", "1/16 스윙 B", "1/16 스윙 C",
            "1/16 스윙 D", "1/16 스윙 E", "1/16 스윙 F",
            "1/8 스윙 A", "1/8 스윙 B", "1/8 스윙 C",
            "1/8 스윙 D", "1/8 스윙 E", "1/8 스윙 F",
            "다섯잇단 4분음표", "다섯잇단 8분음표", "일곱잇단음표",
            "아홉잇단음표", "16분음표 및 셋잇단 16분음표", "16분음표 및 셋잇단 8분음표",
            "8분음표 및 셋잇단 8분음표",
        ]
        let expected = ["1/1": 1, "1/2": 2, "1/4": 3, "1/8": 4, "1/16": 5,
                        "1/32": 6, "1/64": 7, "1/4T": 9, "1/8T": 10, "1/16T": 11]
        let f = QuantizeSafetyFixture(titles: titles)
        f.regionOpen = false
        f.drawSection()
        f.b.setAttribute(f.value, "AXDescription", "퀀타이즈, 끔")
        let result = await f.run(grid: grid)
        #expect(result.isSuccess, "\(result.message)")
        let index = try #require(expected[grid])
        #expect(f.currentValue == titles[index])
        #expect(f.sectionPresses == ["region", "region"])
        #expect(f.runtime.ax.children(f.app).isEmpty)
    }
}

@Test func quantizeRejectsUnselectedRestoreTwin() async throws {
    let f = QuantizeSafetyFixture.batch()
    f.select(Array(f.regions.prefix(2)))
    for (index, beat) in [(0, 1), (2, 3)] {
        f.b.setAttribute(f.regions[index], "AXDescription", "Twin")
        f.b.setAttribute(f.regions[index], "AXHelp",
            "Region starts at 1 bar \(beat) beats and ends at 2 bars, MIDI region.")
    }
    let result = await f.run()
    try expectQuantizeRefusal(result, written: false, reason: "selection_incomplete")
    #expect(f.popupPresses == 0)
    for (i, region) in f.regions.enumerated() {
        let selected = try #require(f.b.attributeValue(region, "AXSelected") as? Bool)
        do {
            let held = selected == (i < 2)
            #expect(held)
        }
    }
}
