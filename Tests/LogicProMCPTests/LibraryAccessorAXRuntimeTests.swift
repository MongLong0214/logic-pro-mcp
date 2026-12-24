@preconcurrency import ApplicationServices
import CoreGraphics
import Foundation
import Testing
@testable import LogicProMCP

private func libraryAXPoint(_ x: CGFloat, _ y: CGFloat) -> AXValue {
    var point = CGPoint(x: x, y: y)
    return AXValueCreate(.cgPoint, &point)!
}

private func libraryAXSize(_ width: CGFloat, _ height: CGFloat) -> AXValue {
    var size = CGSize(width: width, height: height)
    return AXValueCreate(.cgSize, &size)!
}

private final class LibraryDoubleClickRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [CGPoint] = []

    func record(_ point: CGPoint) -> Bool {
        lock.lock()
        storage.append(point)
        lock.unlock()
        return true
    }

    func points() -> [CGPoint] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

private final class LibraryClickRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [CGPoint] = []

    func record(_ point: CGPoint) -> Bool {
        lock.lock()
        storage.append(point)
        lock.unlock()
        return true
    }

    func points() -> [CGPoint] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

private final class LibraryEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []

    func record(_ event: String) {
        lock.lock()
        storage.append(event)
        lock.unlock()
    }

    func events() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

/// `browserChildrenReads`, when supplied, counts every census the browser
/// subtree serves. `waitForSegmentVisible` re-reads that subtree once per poll,
/// so the count is how many times the wait loop turned — a property of the
/// implementation rather than of the machine running it (#804).
private func makeLibraryPanelFixture(
    browserChildrenReads: MutableBox<Int>? = nil
) -> (
    builder: FakeAXRuntimeBuilder,
    app: AXUIElement,
    window: AXUIElement,
    browser: AXUIElement,
    runtime: AXLogicProElements.Runtime,
    library: LibraryAccessor.Runtime,
    categoryList: AXUIElement,
    presetList: AXUIElement,
    horizontalScrollBar: AXUIElement
) {
    let builder = FakeAXRuntimeBuilder()
    let app = builder.element(10_000)
    let window = builder.element(10_001)
    let browser = builder.element(10_002)
    let categoryList = builder.element(10_003)
    let presetList = builder.element(10_004)
    let bass = builder.element(10_005)
    let drums = builder.element(10_006)
    let sub = builder.element(10_007)
    let funky = builder.element(10_008)
    let horizontalScrollBar = builder.element(10_009)

    builder.setAttribute(app, kAXMainWindowAttribute as String, window)
    builder.setChildren(window, [browser])
    builder.setAttribute(browser, kAXRoleAttribute as String, kAXBrowserRole as String)
    builder.setAttribute(browser, kAXDescriptionAttribute as String, "Library")
    builder.setAttribute(browser, kAXParentAttribute as String, window)
    builder.setChildren(browser, [categoryList, presetList, horizontalScrollBar])

    builder.setAttribute(categoryList, kAXRoleAttribute as String, kAXListRole as String)
    builder.setChildren(categoryList, [bass, drums])
    builder.setAttribute(presetList, kAXRoleAttribute as String, kAXListRole as String)
    builder.setChildren(presetList, [sub, funky])
    builder.setAttribute(horizontalScrollBar, kAXRoleAttribute as String, kAXScrollBarRole as String)
    builder.setAttribute(horizontalScrollBar, kAXOrientationAttribute as String, kAXHorizontalOrientationValue as String)
    builder.setAttribute(horizontalScrollBar, kAXValueAttribute as String, NSNumber(value: 1))

    for (element, value, x, y, parent) in [
        (bass, "Bass", CGFloat(100), CGFloat(100), categoryList),
        (drums, "Drums", CGFloat(100), CGFloat(130), categoryList),
        (sub, "Sub", CGFloat(260), CGFloat(100), presetList),
        (funky, "Funky", CGFloat(260), CGFloat(130), presetList),
    ] {
        builder.setAttribute(element, kAXRoleAttribute as String, kAXStaticTextRole as String)
        builder.setAttribute(element, kAXValueAttribute as String, value)
        builder.setAttribute(element, kAXPositionAttribute as String, libraryAXPoint(x, y))
        builder.setAttribute(element, kAXSizeAttribute as String, libraryAXSize(80, 20))
        builder.setAttribute(element, kAXParentAttribute as String, parent)
    }

    builder.setAttribute(categoryList, kAXSelectedChildrenAttribute as String, [bass])
    builder.setAttribute(presetList, kAXSelectedChildrenAttribute as String, [sub])

    var countBrowserChildren: (@Sendable (AXUIElement) -> [AXUIElement]?)?
    if let browserChildrenReads {
        countBrowserChildren = { element in
            if CFEqual(element, browser) { browserChildrenReads.value += 1 }
            return nil
        }
    }
    let runtime = builder.makeLogicRuntime(
        appElement: app,
        childrenHandler: countBrowserChildren,
        setAttributeHandler: nil,
        performActionHandler: nil
    )
    let library = LibraryAccessor.Runtime(
        ax: runtime.ax,
        postMouseClick: { _ in true },
        postMouseDoubleClick: { _ in true }
    )
    return (builder, app, window, browser, runtime, library, categoryList, presetList, horizontalScrollBar)
}

@Test func libraryAccessorEnumerateUsesInjectedAXRuntimeForColumnsAndSelection() {
    let fixture = makeLibraryPanelFixture()

    let inventory = LibraryAccessor.enumerate(runtime: fixture.runtime)

    #expect(inventory?.categories == ["Bass", "Drums"])
    #expect(inventory?.presetsByCategory["Bass"] == ["Sub", "Funky"])
    #expect(inventory?.currentCategory == "Bass")
    #expect(inventory?.currentPreset == "Sub")
    #expect(LibraryAccessor.currentPresets(runtime: fixture.runtime) == ["Sub", "Funky"])
    #expect(LibraryAccessor.isLibraryPanelOpen(runtime: fixture.runtime))
}

@Test func libraryAccessorEnumerateReadsRightmostSelectedPresetForDeepColumns() {
    let fixture = makeLibraryPanelFixture()
    let leafList = fixture.builder.element(10_010)
    let acid = fixture.builder.element(10_011)

    fixture.builder.setChildren(
        fixture.browser,
        [fixture.categoryList, fixture.presetList, leafList, fixture.horizontalScrollBar]
    )
    fixture.builder.setAttribute(leafList, kAXRoleAttribute as String, kAXListRole as String)
    fixture.builder.setChildren(leafList, [acid])
    fixture.builder.setAttribute(acid, kAXRoleAttribute as String, kAXStaticTextRole as String)
    fixture.builder.setAttribute(acid, kAXValueAttribute as String, "Acid Etched Bass")
    fixture.builder.setAttribute(acid, kAXPositionAttribute as String, libraryAXPoint(420, 100))
    fixture.builder.setAttribute(acid, kAXSizeAttribute as String, libraryAXSize(120, 20))
    fixture.builder.setAttribute(acid, kAXParentAttribute as String, leafList)
    fixture.builder.setAttribute(fixture.presetList, kAXSelectedChildrenAttribute as String, [
        fixture.builder.element(10_007),
    ])
    fixture.builder.setAttribute(leafList, kAXSelectedChildrenAttribute as String, [acid])

    let inventory = LibraryAccessor.enumerate(runtime: fixture.runtime)

    #expect(inventory?.currentCategory == "Bass")
    #expect(inventory?.currentPreset == "Acid Etched Bass")
}

@Test func qualificationLibraryPanelReaderUsesOwnedListsForTwoColumnSnapshot() throws {
    let fixture = makeLibraryPanelFixture()

    let snapshot = try #require(QualificationLibraryPanelReader.snapshot(runtime: fixture.runtime))

    #expect(snapshot.categories == ["Bass", "Drums"])
    #expect(snapshot.presetsByCategory == ["Bass": ["Sub", "Funky"]])
    #expect(snapshot.currentCategory == "Bass")
    #expect(snapshot.currentPreset == "Sub")
}

@Test func qualificationLibraryPanelReaderRefusesAmbiguousExactBrowserOwnership() throws {
    let fixture = makeLibraryPanelFixture()
    let competingBrowser = fixture.builder.element(10_100)
    fixture.builder.setAttribute(
        competingBrowser,
        kAXRoleAttribute as String,
        kAXBrowserRole as String
    )
    fixture.builder.setAttribute(
        competingBrowser,
        kAXDescriptionAttribute as String,
        "Library"
    )
    fixture.builder.setAttribute(
        competingBrowser,
        kAXParentAttribute as String,
        fixture.window
    )
    fixture.builder.setChildren(competingBrowser, [])
    fixture.builder.setChildren(fixture.window, [fixture.browser, competingBrowser])

    #expect(QualificationLibraryPanelReader.snapshot(runtime: fixture.runtime) == nil)
    let object = try #require(JSONSerialization.jsonObject(
        with: QualificationLibraryPanelReader.read(runtime: fixture.runtime)
    ) as? [String: Any])
    let available = try #require(object["available"] as? Bool)
    #expect(!available)
    #expect(object["reason"] as? String == "explicit_library_panel_unavailable")
}

@Test func qualificationLibraryPanelReaderKeepsDeepSelectedLeafOutsideImmediatePresetList() throws {
    let fixture = makeLibraryPanelFixture()
    let leafList = fixture.builder.element(10_110)
    let acid = fixture.builder.element(10_111)
    fixture.builder.setChildren(
        fixture.browser,
        [fixture.categoryList, fixture.presetList, leafList, fixture.horizontalScrollBar]
    )
    fixture.builder.setAttribute(leafList, kAXRoleAttribute as String, kAXListRole as String)
    fixture.builder.setChildren(leafList, [acid])
    fixture.builder.setAttribute(acid, kAXRoleAttribute as String, kAXStaticTextRole as String)
    fixture.builder.setAttribute(acid, kAXValueAttribute as String, "Acid Etched Bass")
    fixture.builder.setAttribute(acid, kAXPositionAttribute as String, libraryAXPoint(420, 100))
    fixture.builder.setAttribute(acid, kAXSizeAttribute as String, libraryAXSize(120, 20))
    fixture.builder.setAttribute(acid, kAXParentAttribute as String, leafList)
    fixture.builder.setAttribute(leafList, kAXSelectedChildrenAttribute as String, [acid])

    let snapshot = try #require(QualificationLibraryPanelReader.snapshot(runtime: fixture.runtime))

    #expect(snapshot.presetsByCategory == ["Bass": ["Sub", "Funky"]])
    #expect(snapshot.currentPreset == "Acid Etched Bass")
}

@Test func qualificationLibraryPanelReaderPreservesObservedOneColumnShape() throws {
    let fixture = makeLibraryPanelFixture()
    fixture.builder.setChildren(
        fixture.browser,
        [fixture.categoryList, fixture.horizontalScrollBar]
    )

    let snapshot = try #require(QualificationLibraryPanelReader.snapshot(runtime: fixture.runtime))

    #expect(snapshot.categories == ["Bass", "Drums"])
    #expect(snapshot.presetsByCategory.isEmpty)
    #expect(snapshot.currentCategory == nil)
    #expect(snapshot.currentPreset == nil)
}

@Test func qualificationLibraryPanelReaderSupportsOutlineColumnsAtBrowserDepthSix() throws {
    let fixture = makeLibraryPanelFixture()
    fixture.builder.setAttribute(
        fixture.categoryList,
        kAXRoleAttribute as String,
        kAXOutlineRole as String
    )
    fixture.builder.setAttribute(
        fixture.presetList,
        kAXRoleAttribute as String,
        kAXOutlineRole as String
    )
    let bass = fixture.builder.element(10_005)
    let drums = fixture.builder.element(10_006)
    let wrappers = (0 ..< 4).map { fixture.builder.element(10_120 + $0) }
    fixture.builder.setChildren(fixture.categoryList, [wrappers[0]])
    for index in wrappers.indices {
        fixture.builder.setAttribute(
            wrappers[index],
            kAXRoleAttribute as String,
            kAXGroupRole as String
        )
        fixture.builder.setAttribute(
            wrappers[index],
            kAXParentAttribute as String,
            index == 0 ? fixture.categoryList : wrappers[index - 1]
        )
        fixture.builder.setChildren(
            wrappers[index],
            index == wrappers.count - 1 ? [bass, drums] : [wrappers[index + 1]]
        )
    }
    fixture.builder.setAttribute(
        bass,
        kAXParentAttribute as String,
        wrappers[wrappers.count - 1]
    )
    fixture.builder.setAttribute(
        drums,
        kAXParentAttribute as String,
        wrappers[wrappers.count - 1]
    )

    let product = try #require(LibraryAccessor.enumerate(runtime: fixture.runtime))
    let snapshot = try #require(QualificationLibraryPanelReader.snapshot(runtime: fixture.runtime))

    #expect(product.categories == ["Bass", "Drums"])
    #expect(snapshot.categories == product.categories)
    #expect(snapshot.presetsByCategory == product.presetsByCategory)
    #expect(snapshot.currentCategory == product.currentCategory)
    #expect(snapshot.currentPreset == product.currentPreset)
}

@Test func qualificationLibraryPanelReaderReturnsExplicitUnavailableSentinel() throws {
    let fixture = makeLibraryPanelFixture()
    fixture.builder.setAttribute(
        fixture.browser,
        kAXDescriptionAttribute as String,
        "Files"
    )

    let data = try QualificationLibraryPanelReader.read(runtime: fixture.runtime)
    let object = try #require(
        JSONSerialization.jsonObject(with: data) as? [String: Any]
    )

    let available = try #require(object["available"] as? Bool)
    #expect(!available)
    #expect(object["reason"] as? String == "explicit_library_panel_unavailable")
    #expect(object["categories"] == nil)
}

@Test func libraryAccessorSegmentVisibleDetectsRowInVisibleBrowser() {
    // #135 — selectPath's segment-timing hardening polls for the next
    // segment's AXStaticText. `segmentIsVisible` is the read-only primitive
    // that poll uses: present rows → true, absent rows → false.
    let fixture = makeLibraryPanelFixture()

    #expect(LibraryAccessor.segmentIsVisible(named: "Sub", runtime: fixture.runtime))
    #expect(LibraryAccessor.segmentIsVisible(named: "Bass", runtime: fixture.runtime))
    #expect(!LibraryAccessor.segmentIsVisible(named: "Acid Etched Bass", runtime: fixture.runtime))
}

@Test func libraryAccessorSegmentVisibleCanRequireRightmostColumn() {
    let fixture = makeLibraryPanelFixture()

    #expect(LibraryAccessor.segmentIsVisible(named: "Bass", runtime: fixture.runtime))
    #expect(!LibraryAccessor.segmentIsVisible(
        named: "Bass",
        rightmostColumnOnly: true,
        runtime: fixture.runtime
    ))
    #expect(LibraryAccessor.segmentIsVisible(
        named: "Sub",
        rightmostColumnOnly: true,
        runtime: fixture.runtime
    ))
}

@Test func libraryAccessorWaitForSegmentReturnsPromptlyWhenAlreadyVisible() {
    // An already-visible row must return before sleeping or advancing the clock.
    let polls = MutableBox(0)
    let fixture = makeLibraryPanelFixture(browserChildrenReads: polls)
    let clock = MutableBox(Date(timeIntervalSinceReferenceDate: 0))
    let sleeps = MutableBox(0)

    LibraryAccessor.waitForSegmentVisible(
        named: "Sub", timeout: 1.0, pollInterval: 0.02, runtime: fixture.runtime,
        now: { clock.value },
        sleep: { interval in
            sleeps.value += 1
            clock.value = clock.value.addingTimeInterval(interval)
        }
    )

    let returnedOnTheFirstLook = polls.value <= 4
    #expect(returnedOnTheFirstLook)
    #expect(sleeps.value == 0)
    #expect(clock.value.timeIntervalSinceReferenceDate == 0)
}

@Test func libraryAccessorWaitForRightmostSegmentIgnoresSameNamedLeftColumn() {
    // "Bass" exists, but only in the left column, so the rightmost-only wait
    // must reach its deadline instead of accepting it. A real clock cannot
    // promise a minimum census count: one delayed read can consume the deadline.
    // Virtual time keeps the repeat-read witness without depending on scheduling.
    let polls = MutableBox(0)
    let fixture = makeLibraryPanelFixture(browserChildrenReads: polls)
    let clock = MutableBox(Date(timeIntervalSinceReferenceDate: 0))
    let sleeps = MutableBox(0)

    LibraryAccessor.waitForSegmentVisible(
        named: "Bass",
        timeout: 0.12,
        pollInterval: 0.02,
        rightmostColumnOnly: true,
        runtime: fixture.runtime,
        now: { clock.value },
        sleep: { interval in
            sleeps.value += 1
            clock.value = clock.value.addingTimeInterval(interval)
        }
    )

    let polledToTheDeadline = polls.value >= 3
    #expect(polledToTheDeadline)
    #expect(sleeps.value == 6)
    #expect(clock.value.timeIntervalSinceReferenceDate >= 0.12)
}

@Test func libraryAccessorWaitReturnsWhenTheRightmostRowArrivesBeforeTheDeadline() {
    let fixture = makeLibraryPanelFixture()
    let clock = MutableBox(Date(timeIntervalSinceReferenceDate: 0))
    let sleeps = MutableBox(0)
    LibraryAccessor.waitForSegmentVisible(
        named: "Bass", timeout: 1, pollInterval: 0.02,
        rightmostColumnOnly: true, runtime: fixture.runtime,
        now: { clock.value },
        sleep: { interval in
            sleeps.value += 1
            clock.value = clock.value.addingTimeInterval(interval)
            if sleeps.value == 2 {
                fixture.builder.setAttribute(
                    fixture.builder.element(10_007), kAXValueAttribute as String, "Bass")
            }
        }
    )
    #expect(sleeps.value == 2)
    #expect(clock.value.timeIntervalSinceReferenceDate == 0.04)
    #expect(fixture.builder.actionCalls.isEmpty)
    #expect(fixture.builder.setCalls.isEmpty)
}

@Test func libraryAccessorWaitStopsWhenOneReadConsumesTheDeadline() {
    let fixture = makeLibraryPanelFixture()
    let clock = MutableBox(Date(timeIntervalSinceReferenceDate: 0))
    let sleeps = MutableBox(0)
    // The AX getter advances virtual time during the census, modelling a slow
    // read without sleeping on the host or demanding extra production polls.
    let runtime = fixture.builder.makeLogicRuntime(
        appElement: fixture.app,
        childrenHandler: { element in
            if CFEqual(element, fixture.browser) {
                clock.value = Date(timeIntervalSinceReferenceDate: 0.2)
            }
            return nil
        },
        setAttributeHandler: nil,
        performActionHandler: nil
    )
    LibraryAccessor.waitForSegmentVisible(
        named: "Bass", timeout: 0.12, pollInterval: 0.02,
        rightmostColumnOnly: true, runtime: runtime,
        now: { clock.value },
        sleep: { interval in
            sleeps.value += 1
            clock.value = clock.value.addingTimeInterval(interval)
        }
    )
    #expect(sleeps.value == 1)
    #expect(clock.value.timeIntervalSinceReferenceDate == 0.22)
    #expect(fixture.builder.actionCalls.isEmpty)
    #expect(fixture.builder.setCalls.isEmpty)
}

@Test func libraryAccessorSelectionUsesInjectedSetAttributeAndActionRuntime() {
    let fixture = makeLibraryPanelFixture()

    #expect(LibraryAccessor.selectCategory(
        named: "Bass",
        runtime: fixture.runtime,
        library: fixture.library
    ))
    #expect(LibraryAccessor.selectPreset(
        named: "Sub",
        runtime: fixture.runtime,
        library: fixture.library
    ))
    #expect(LibraryAccessor.setInstrument(
        category: "Bass",
        preset: "Sub",
        settleDelay: 0,
        runtime: fixture.runtime,
        library: fixture.library
    ))

    #expect(fixture.builder.setCalls.contains { $0.attribute == kAXSelectedChildrenAttribute as String })
    #expect(fixture.builder.actionCalls.contains { $0.action == kAXPressAction as String })
}

@Test func libraryAccessorPresetMatchesAXTextWithFilesystemPadding() {
    let fixture = makeLibraryPanelFixture()
    let padded = fixture.builder.element(10_008)
    fixture.builder.setAttribute(padded, kAXValueAttribute as String, "Padded Sub ")

    #expect(LibraryAccessor.selectPreset(
        named: "Padded Sub",
        runtime: fixture.runtime,
        library: fixture.library
    ))
}

@Test func libraryAccessorCategoryClicksBeforeAXCanScheduleAColumnSlide() {
    let fixture = makeLibraryPanelFixture()
    let clicks = LibraryClickRecorder()
    let library = LibraryAccessor.Runtime(
        ax: fixture.runtime.ax,
        postMouseClick: { point in
            #expect(fixture.builder.actionCalls.isEmpty)
            #expect(!fixture.builder.setCalls.contains { $0.attribute == kAXSelectedChildrenAttribute as String })
            return clicks.record(point)
        },
        postMouseDoubleClick: { _ in false }
    )

    #expect(LibraryAccessor.selectCategory(
        named: "Bass",
        runtime: fixture.runtime,
        library: library
    ))
    #expect(clicks.points().count == 1)
}

@Test func libraryAccessorCategoryDoesNotTriggerAXSlideBeforeClicking() {
    // A one-column-wide Library slides the moment the category is selected
    // over AX (measured on Logic 12.3.1: Synthesizer x=0 → x=-227 before any
    // click). The row now under the old point belongs to the next column, so
    // clicking there opens the wrong subfolder.
    let fixture = makeLibraryPanelFixture()
    let bass = fixture.builder.element(10_005)
    let clicks = LibraryClickRecorder()
    let runtime = fixture.builder.makeLogicRuntime(
        appElement: fixture.app,
        setAttributeHandler: nil,
        performActionHandler: { element, action in
            if CFEqual(element, bass), action == kAXPressAction as String {
                fixture.builder.setAttribute(bass, kAXPositionAttribute as String, libraryAXPoint(-127, 100))
            }
            return true
        }
    )
    let library = LibraryAccessor.Runtime(
        ax: runtime.ax,
        postMouseClick: { point in
            clicks.record(point)
        },
        postMouseDoubleClick: { _ in false }
    )

    #expect(LibraryAccessor.selectCategory(
        named: "Bass",
        runtime: runtime,
        library: library
    ))
    #expect(clicks.points() == [CGPoint(x: 140, y: 110)])
    #expect(AXHelpers.getPosition(bass, runtime: runtime.ax) == CGPoint(x: 100, y: 100))
}

@Test func libraryAccessorCategoryCannotSucceedFromAnUnreadablePosition() {
    let fixture = makeLibraryPanelFixture()
    let bass = fixture.builder.element(10_005)
    let pressed = MutableBox(false)
    let runtime = fixture.builder.makeLogicRuntime(
        appElement: fixture.app,
        attributeValueHandler: { element, attribute in
            if CFEqual(element, bass), attribute == kAXPositionAttribute as String, pressed.value {
                return .some(nil)
            }
            return nil
        },
        setAttributeHandler: { _, _, _ in false },
        performActionHandler: { _, _ in pressed.value = true; return false }
    )
    let library = LibraryAccessor.Runtime(
        ax: runtime.ax,
        postMouseClick: { _ in false },
        postMouseDoubleClick: { _ in false }
    )
    #expect(!LibraryAccessor.selectCategory(named: "Bass", runtime: runtime, library: library))
}

@Test func libraryAccessorSelectsCompletePathThroughOneVisibleColumn() {
    let fixture = makeLibraryPanelFixture()
    let bass = fixture.builder.element(10_005)
    let drums = fixture.builder.element(10_006)
    let sub = fixture.builder.element(10_007)
    let funky = fixture.builder.element(10_008)
    let leafList = fixture.builder.element(10_010)
    let leaf = fixture.builder.element(10_011)
    fixture.builder.setFrame(fixture.browser, x: 80, y: 80, width: 180, height: 180)
    fixture.builder.setRole(leafList, kAXListRole as String)
    fixture.builder.setRole(leaf, kAXStaticTextRole as String)
    fixture.builder.setAttribute(leaf, kAXValueAttribute as String, "Deep Bass")
    fixture.builder.setFrame(leaf, x: 100, y: 100, width: 80, height: 20)
    fixture.builder.setChildren(leafList, [leaf])
    let clicks = LibraryClickRecorder()
    let doubleClicks = LibraryDoubleClickRecorder()
    let library = LibraryAccessor.Runtime(
        ax: fixture.runtime.ax,
        postMouseClick: { point in
            let first = clicks.points().isEmpty
            for element in [bass, drums] {
                fixture.builder.setAttribute(element, kAXPositionAttribute as String, libraryAXPoint(first ? -80 : -240, 100))
            }
            for element in [sub, funky] {
                fixture.builder.setAttribute(element, kAXPositionAttribute as String, libraryAXPoint(first ? 100 : -80, 100))
            }
            if !first {
                fixture.builder.setChildren(fixture.browser, [fixture.categoryList, fixture.presetList, leafList, fixture.horizontalScrollBar])
            }
            return clicks.record(point)
        },
        postMouseDoubleClick: { doubleClicks.record($0) }
    )
    #expect(LibraryAccessor.selectPath(
        segments: ["Bass", "Sub", "Deep Bass"], settleDelay: 0,
        runtime: fixture.runtime, library: library
    ))
    #expect(clicks.points().count == 2)
    #expect(doubleClicks.points() == [CGPoint(x: 140, y: 110)])
}

@Test func libraryAccessorCategoryResetsHorizontalBrowserScrollBeforeSelection() {
    let fixture = makeLibraryPanelFixture()

    #expect(
        (fixture.builder.attributeValue(
            fixture.horizontalScrollBar,
            kAXValueAttribute as String
        ) as? NSNumber)?.intValue == 1
    )
    #expect(LibraryAccessor.selectCategory(
        named: "Bass",
        runtime: fixture.runtime,
        library: fixture.library
    ))
    #expect(
        (fixture.builder.attributeValue(
            fixture.horizontalScrollBar,
            kAXValueAttribute as String
        ) as? NSNumber)?.intValue == 0
    )
}

@Test func libraryAccessorCategoryResetsHorizontalSiblingScrollBeforeSelection() {
    let fixture = makeLibraryPanelFixture()
    let siblingScrollBar = fixture.builder.element(10_010)

    fixture.builder.setChildren(fixture.window, [fixture.browser, siblingScrollBar])
    fixture.builder.setAttribute(siblingScrollBar, kAXRoleAttribute as String, kAXScrollBarRole as String)
    fixture.builder.setAttribute(siblingScrollBar, kAXOrientationAttribute as String, kAXHorizontalOrientationValue as String)
    fixture.builder.setAttribute(siblingScrollBar, kAXValueAttribute as String, NSNumber(value: 1))

    #expect(LibraryAccessor.selectCategory(
        named: "Bass",
        runtime: fixture.runtime,
        library: fixture.library
    ))
    #expect(
        (fixture.builder.attributeValue(
            siblingScrollBar,
            kAXValueAttribute as String
        ) as? NSNumber)?.intValue == 0
    )
}

@Test func libraryAccessorPresetFallsBackToNativeDoubleClickWhenAXPressCannotComplete() {
    let fixture = makeLibraryPanelFixture()
    let doubleClicks = LibraryDoubleClickRecorder()
    let runtime = fixture.builder.makeLogicRuntime(
        appElement: fixture.app,
        setAttributeHandler: nil,
        performActionHandler: { _, action in
            action != kAXPressAction as String
        }
    )
    let library = LibraryAccessor.Runtime(
        ax: runtime.ax,
        postMouseClick: { _ in false },
        postMouseDoubleClick: { point in
            doubleClicks.record(point)
        }
    )

    #expect(LibraryAccessor.selectPreset(
        named: "Sub",
        runtime: runtime,
        library: library
    ))
    #expect(doubleClicks.points().count == 1)
}

@Test func libraryAccessorPresetCommitsWithNativeDoubleClickAfterAXSelection() {
    let fixture = makeLibraryPanelFixture()
    let doubleClicks = LibraryDoubleClickRecorder()
    let library = LibraryAccessor.Runtime(
        ax: fixture.runtime.ax,
        postMouseClick: { _ in false },
        postMouseDoubleClick: { point in
            doubleClicks.record(point)
        }
    )

    #expect(LibraryAccessor.selectPreset(
        named: "Sub",
        runtime: fixture.runtime,
        library: library
    ))
    #expect(doubleClicks.points().count == 1)
}

@Test func libraryAccessorPresetDoesNotClickSameNamedLeftColumnCategory() {
    let fixture = makeLibraryPanelFixture()
    let clicks = LibraryClickRecorder()
    let doubleClicks = LibraryDoubleClickRecorder()
    fixture.builder.setAttribute(fixture.categoryList, kAXPositionAttribute as String, libraryAXPoint(80, 80))
    fixture.builder.setAttribute(fixture.categoryList, kAXSizeAttribute as String, libraryAXSize(360, 180))
    fixture.builder.setAttribute(fixture.presetList, kAXPositionAttribute as String, libraryAXPoint(80, 80))
    fixture.builder.setAttribute(fixture.presetList, kAXSizeAttribute as String, libraryAXSize(360, 180))
    let library = LibraryAccessor.Runtime(
        ax: fixture.runtime.ax,
        postMouseClick: { point in
            clicks.record(point)
        },
        postMouseDoubleClick: { point in
            doubleClicks.record(point)
        }
    )

    #expect(!(LibraryAccessor.selectPreset(
        named: "Bass",
        runtime: fixture.runtime,
        library: library
    )))
    #expect(clicks.points().isEmpty)
    #expect(doubleClicks.points().isEmpty)
}

@Test func libraryAccessorPresetRequiresASecondVisibleColumn() {
    let fixture = makeLibraryPanelFixture()
    let clicks = LibraryClickRecorder()
    let doubleClicks = LibraryDoubleClickRecorder()
    fixture.builder.setChildren(fixture.browser, [fixture.categoryList, fixture.horizontalScrollBar])
    let library = LibraryAccessor.Runtime(
        ax: fixture.runtime.ax,
        postMouseClick: { point in
            clicks.record(point)
        },
        postMouseDoubleClick: { point in
            doubleClicks.record(point)
        }
    )

    #expect(!(LibraryAccessor.selectPreset(
        named: "Bass",
        commit: false,
        runtime: fixture.runtime,
        library: library
    )))
    #expect(clicks.points().isEmpty)
    #expect(doubleClicks.points().isEmpty)
}

@Test func libraryAccessorPresetSearchesRightmostColumnWithVerticalScroll() {
    let fixture = makeLibraryPanelFixture()
    let verticalScrollBar = fixture.builder.element(10_010)
    let festivalDrop = fixture.builder.element(10_011)
    let doubleClicks = LibraryDoubleClickRecorder()
    let events = LibraryEventRecorder()

    fixture.builder.setChildren(
        fixture.browser,
        [fixture.categoryList, fixture.presetList, fixture.horizontalScrollBar, verticalScrollBar]
    )
    fixture.builder.setAttribute(verticalScrollBar, kAXRoleAttribute as String, kAXScrollBarRole as String)
    fixture.builder.setAttribute(verticalScrollBar, kAXOrientationAttribute as String, kAXVerticalOrientationValue as String)
    fixture.builder.setAttribute(verticalScrollBar, kAXValueAttribute as String, NSNumber(value: 0))
    fixture.builder.setAttribute(verticalScrollBar, kAXPositionAttribute as String, libraryAXPoint(360, 90))
    fixture.builder.setAttribute(verticalScrollBar, kAXSizeAttribute as String, libraryAXSize(16, 240))

    fixture.builder.setAttribute(festivalDrop, kAXRoleAttribute as String, kAXStaticTextRole as String)
    fixture.builder.setAttribute(festivalDrop, kAXValueAttribute as String, "Festival Drop")
    fixture.builder.setAttribute(festivalDrop, kAXPositionAttribute as String, libraryAXPoint(260, 160))
    fixture.builder.setAttribute(festivalDrop, kAXSizeAttribute as String, libraryAXSize(120, 20))
    fixture.builder.setAttribute(festivalDrop, kAXParentAttribute as String, fixture.presetList)

    let runtime = fixture.builder.makeLogicRuntime(
        appElement: fixture.app,
        setAttributeHandler: { element, attribute, value in
            if fixture.builder.elementID(element) == fixture.builder.elementID(verticalScrollBar),
               attribute == kAXValueAttribute as String,
               let number = value as? NSNumber,
               number.doubleValue >= 0.2 {
                events.record("vertical-scroll")
                fixture.builder.setChildren(fixture.presetList, [festivalDrop])
            }
            fixture.builder.setAttribute(element, attribute, value)
            return true
        },
        performActionHandler: { _, _ in true }
    )
    let library = LibraryAccessor.Runtime(
        ax: runtime.ax,
        postMouseClick: { _ in false },
        postMouseDoubleClick: { point in
            doubleClicks.record(point)
        }
    )

    #expect(LibraryAccessor.selectPreset(
        named: "Festival Drop",
        runtime: runtime,
        library: library
    ))
    #expect(events.events().contains("vertical-scroll"))
    #expect(doubleClicks.points().count == 1)
}

@Test func libraryAccessorPresetCanSelectIntermediateFolderWithoutDoubleClickCommit() {
    let fixture = makeLibraryPanelFixture()
    let doubleClicks = LibraryDoubleClickRecorder()
    let library = LibraryAccessor.Runtime(
        ax: fixture.runtime.ax,
        postMouseClick: { _ in false },
        postMouseDoubleClick: { point in
            doubleClicks.record(point)
        }
    )

    #expect(LibraryAccessor.selectPreset(
        named: "Sub",
        commit: false,
        runtime: fixture.runtime,
        library: library
    ))
    #expect(doubleClicks.points().isEmpty)
}

@Test func libraryAccessorIntermediateFolderUsesNativeClickWithoutDoubleClickCommit() {
    let fixture = makeLibraryPanelFixture()
    let clicks = LibraryClickRecorder()
    let doubleClicks = LibraryDoubleClickRecorder()
    let library = LibraryAccessor.Runtime(
        ax: fixture.runtime.ax,
        postMouseClick: { point in
            clicks.record(point)
        },
        postMouseDoubleClick: { point in
            doubleClicks.record(point)
        }
    )

    #expect(LibraryAccessor.selectPreset(
        named: "Sub",
        commit: false,
        runtime: fixture.runtime,
        library: library
    ))
    #expect(clicks.points().count == 1)
    #expect(doubleClicks.points().isEmpty)
}

@Test func libraryAccessorPresetClickUsesPointCapturedBeforeAXMutation() {
    let fixture = makeLibraryPanelFixture()
    let sub = fixture.builder.element(10_007)
    let clicks = LibraryClickRecorder()
    let runtime = fixture.builder.makeLogicRuntime(
        appElement: fixture.app,
        setAttributeHandler: { _, attribute, _ in
            if attribute == kAXSelectedChildrenAttribute as String {
                fixture.builder.setAttribute(sub, kAXPositionAttribute as String, libraryAXPoint(100, 100))
            }
            return true
        },
        performActionHandler: { _, _ in
            fixture.builder.setAttribute(sub, kAXPositionAttribute as String, libraryAXPoint(100, 100))
            return true
        }
    )
    let library = LibraryAccessor.Runtime(
        ax: runtime.ax,
        postMouseClick: { point in
            clicks.record(point)
        },
        postMouseDoubleClick: { _ in false }
    )

    #expect(LibraryAccessor.selectPreset(
        named: "Sub",
        commit: false,
        runtime: runtime,
        library: library
    ))
    #expect(clicks.points() == [CGPoint(x: 300, y: 110)])
}

@Test func libraryAccessorIntermediateFolderClicksBeforeAXSelectionCanSlideColumn() {
    let fixture = makeLibraryPanelFixture()
    let events = LibraryEventRecorder()
    let runtime = fixture.builder.makeLogicRuntime(
        appElement: fixture.app,
        setAttributeHandler: { _, attribute, _ in
            if attribute == kAXSelectedChildrenAttribute as String {
                events.record("set")
            }
            return true
        },
        performActionHandler: { _, action in
            if action == kAXPressAction as String {
                events.record("press")
            }
            return true
        }
    )
    let library = LibraryAccessor.Runtime(
        ax: runtime.ax,
        postMouseClick: { _ in
            events.record("click")
            return true
        },
        postMouseDoubleClick: { _ in false }
    )

    #expect(LibraryAccessor.selectPreset(
        named: "Sub",
        commit: false,
        runtime: runtime,
        library: library
    ))
    #expect(events.events().first == "click")
}

@Test func qualificationBrowserWaitsForRowsAndReadsOnlyTheFirstPage() throws {
    let b = FakeAXRuntimeBuilder()
    let app = b.element(1), window = b.element(2), pane = b.element(3)
    let toggle = b.element(4), table = b.element(5), unrelated = b.element(6)
    b.setAttribute(app, kAXMainWindowAttribute, window)
    b.setChildren(window, [unrelated, pane])
    b.setChildren(pane, [table, toggle])
    b.setAttribute(toggle, kAXIdentifierAttribute, "replaceOnSelectionButton")
    b.setAttribute(toggle, kAXParentAttribute, pane)
    for element in [unrelated, table] { b.setAttribute(element, kAXRoleAttribute, kAXTableRole as String) }
    let rows = (0..<201).map { i -> AXUIElement in
        let row = b.element(100 + i), cell = b.element(400 + i), text = b.element(700 + i)
        b.setChildren(row, [cell])
        b.setChildren(cell, [text])
        b.setAttribute(text, kAXRoleAttribute, kAXStaticTextRole as String)
        b.setAttribute(text, kAXValueAttribute, "Patch \(i)")
        return row
    }
    let polls = MutableBox(0), reads = MutableBox(0)
    let events = LibraryEventRecorder()
    let runtime = b.makeLogicRuntime(appElement: app, attributeValueHandler: { element, key in
        if CFEqual(element, table), key == kAXRowsAttribute as String {
            polls.value += 1
            return (polls.value < 4 ? Array(rows.prefix(49)) : rows) as NSArray
        }
        if key == kAXValueAttribute as String { reads.value += 1 }
        return nil
    }, childrenResultHandler: { element in
        if CFEqual(element, table) || CFEqual(element, unrelated) { events.record("entered table") }
        return nil
    }, setAttributeHandler: { _, _, _ in events.record("write"); return false },
       performActionHandler: { _, _ in events.record("press"); return false })
    do {
        let held = QualificationLibraryPanelReader.browserOpen(runtime: runtime) == true
        #expect(held)
    }
    let snapshot = try #require(QualificationLibraryPanelReader.snapshot(runtime: runtime))
    #expect(snapshot.categories == ["Browser"])
    #expect(snapshot.presetsByCategory["Browser"] == (0..<200).map { "Patch \($0)" })
    do {
        let held = snapshot.rows_shown == 201 && snapshot.complete == false
        #expect(held)
    }
    #expect(reads.value == 200)
    #expect(polls.value >= 5)
    b.setChildren(window, [unrelated])
    do {
        let held = QualificationLibraryPanelReader.browserOpen(runtime: runtime) == false
        #expect(held)
    }
    let absent = try QualificationLibraryPanelReader.read(runtime: runtime)
    do {
        let held = sharedJSONObject(String(decoding: absent, as: UTF8.self))?["available"] as? Bool == false
        #expect(held)
    }
    #expect(events.events().isEmpty)
}

private let flatLibrary = #"{"categories":["Browser"],"presetsByCategory":{"Browser":["Bass","Keys"]},"complete":false,"rows_shown":5833,"names_read":2}"#

@Test func qualificationBrowserOracleRequiresAValidExactPage() {
    func accepted(_ text: String, _ read: String) -> Bool {
        SemanticOracleTable.tracksListLibrary.evaluate(
            responseData: Data(text.utf8), readbackData: Data(read.utf8)) == true
    }
    #expect(accepted(flatLibrary, flatLibrary))
    let full = #"{"categories":["Browser"],"presetsByCategory":{"Browser":["Bass"]}}"#
    #expect(accepted(full, full))
    let missing = #"{"categories":["Browser"],"presetsByCategory":{}}"#
    #expect(!accepted(missing, missing))
    for (from, to) in [("Browser", "Library"), ("Bass", ""), ("5833", "2"), ("5833", "1"),
                       ("false", "true"), (#""names_read":2"#, #""names_read":3"#),
                       (#""Bass","Keys""#, ""), (#""rows_shown":5833,"#, "")] {
        let mutant = flatLibrary.replacingOccurrences(of: from, with: to)
        #expect(!accepted(mutant, mutant))
    }
    for mutant in [flatLibrary.replacingOccurrences(of: "5833", with: "5834"),
                   flatLibrary.replacingOccurrences(of: "Bass", with: "Strings")] {
        #expect(!accepted(flatLibrary, mutant))
        #expect(!accepted(mutant, flatLibrary))
    }
}

@Test(arguments: ["ok", "closed pane", "closed focus", "closed answer", "open pane", "open focus",
                  "open answer", "open proof", "open readback", "open cleanup pane", "open cleanup focus"])
func qualificationJudgesBothBrowserCallsBeforeRestoring(_ fault: String) throws {
    let b = FakeAXRuntimeBuilder()
    func observation(_ id: Int) -> QualificationUIObservation {
        .init(focus: .init(element: b.element(id), window: nil, role: nil, subrole: nil,
                           description: nil, windowTitle: nil))
    }
    let tracks = observation(1), browser = observation(2), moved = observation(3)
    let ui = MutableBox(tracks), visible = MutableBox(false)
    let focused = MutableBox(false)
    var calls: [Bool] = []
    let driver = QualificationTransport(
        uiObserver: { ui.value },
        // A group with the same name is not the element the focus was on.
        elementFocuser: { element in
            focused.value = tracks.focus.map { CFEqual($0.element, element) } ?? false
            ui.value = fault == "open cleanup focus" ? moved : tracks
        },
        browserOpen: { _ in visible.value },
        libraryPanelReadback: {
            if fault == "open readback" { throw CocoaError(.fileReadUnknown) }
            return Data(flatLibrary.utf8)
        }, uiSettleSleep: { _ in })
    let result = try driver.qualifyBrowser(before: tracks, list: {
        let phase = calls.isEmpty ? "closed" : "open"
        calls.append(visible.value)
        if fault == phase + " pane" { visible.value.toggle() }
        if fault == phase + " focus" { ui.value = moved }
        return (fault == phase + " answer" ? "{}" : flatLibrary, false)
    }, setVisible: { show in
        if show { ui.value = browser }
        if fault != "open proof" && (show || fault != "open cleanup pane") { visible.value = show }
        return true
    })
    #expect(calls == (fault == "open proof" ? [false] : [false, true]))
    #expect(focused.value)
    #expect(ui.value == (fault == "open cleanup focus" ? moved : tracks))
    do {
        let held = visible.value == (fault == "open cleanup pane")
        #expect(held)
    }
    if fault == "ok" {
        #expect(result.failure == nil)
        #expect(result.readback == Data(flatLibrary.utf8))
    } else {
        let phase = fault.hasPrefix("open cleanup") ? "open cleanup" : String(fault.prefix(while: { $0 != " " }))
        do {
            let held = result.failure?.hasPrefix(phase) == true
            #expect(held)
        }
    }
}
