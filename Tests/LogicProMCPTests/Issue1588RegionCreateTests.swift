@preconcurrency import ApplicationServices
import Foundation
import MCP
import Testing
@testable import LogicProMCP

/// #1588: an empty MIDI region through Create MIDI Region in the shortcut menu of a track's lane.
private final class RegionCreateFake: @unchecked Sendable {
    let builder = FakeAXRuntimeBuilder()
    private let lock = NSRecursiveLock()
    private let app: AXUIElement, item: AXUIElement, menu: AXUIElement
    private let lanes: [AXUIElement]
    private var made: [(element: AXUIElement, bar: Int, track: Int, start: String)] = []
    private var next = 0
    private var head = "20.1.1.1"
    private var moves: [String] = []
    private var movedIntoMenu = false
    private var ticks = 0
    private var walkedRows = 0
    private let browserRow: AXUIElement
    private var _playing = false
    private var pressed: [String] = []
    /// Where Logic puts the region; nil is the playhead. And how many it makes.
    var landsAt: Int?
    var regionsPerPress = 1
    var isInstrument = true
    /// How many parts of its position Logic shows, and whether Go To Position works.
    var shownParts = 2
    var takesPosition = true
    /// What the selection of the track answers.
    var selection = ChannelResult.success(HonestContract.encodeStateA())
    var menuClock: LateMenuClock?
    var expireAfterCreation = false
    /// The menu comes only after the request has stopped looking for it, and whether it can be cancelled.
    var menuIsLate = false
    var menuTakesCancel = true
    /// Logic puts the region on the third beat.
    var landsOffTheBar = false

    init(regions: [(bar: Int, track: Int)] = []) {
        app = builder.element(1); item = builder.element(2); menu = builder.element(3)
        let window = builder.element(10), rail = builder.element(11), content = builder.element(12)
        let bar = builder.element(13)
        // The Browser: thousands of rows, and none of them is asked for.
        let browser = builder.element(14)
        browserRow = builder.element(15)
        builder.setAttribute(browser, kAXRoleAttribute as String, kAXTableRole as String)
        builder.setAttribute(browserRow, kAXRoleAttribute as String, kAXRowRole as String)
        builder.setChildren(browser, [browserRow])
        lanes = [builder.element(20), builder.element(21)]
        builder.setAttribute(app, kAXMainWindowAttribute as String, window)
        builder.setAttribute(app, kAXWindowsAttribute as String, [window])
        builder.setAttribute(app, kAXMenuBarAttribute as String, bar)
        for (element, role, title) in [
            (window, kAXWindowRole, "P - 트랙"), (menu, kAXMenuRole, ""), (item, kAXMenuItemRole, "MIDI 리전 생성"),
            (bar, kAXMenuBarRole, ""),
        ] {
            builder.setAttribute(element, kAXRoleAttribute as String, role as String)
            builder.setAttribute(element, kAXTitleAttribute as String, title)
        }
        for (element, name) in [(rail, "트랙 헤더"), (content, "트랙 콘텐츠")] {
            builder.setAttribute(element, kAXRoleAttribute as String, kAXGroupRole as String)
            builder.setAttribute(element, kAXDescriptionAttribute as String, name)
        }
        var headers: [AXUIElement] = []
        for track in 0..<2 {
            let header = builder.element(30 + track), name = builder.element(40 + track)
            builder.setAttribute(header, kAXRoleAttribute as String, kAXLayoutItemRole as String)
            builder.setAttribute(header, kAXDescriptionAttribute as String, "트랙 \(track + 1) “\(["Bass", "Lyrics"][track])”")
            builder.setAttribute(name, kAXRoleAttribute as String, kAXTextFieldRole as String)
            builder.setAttribute(name, kAXDescriptionAttribute as String, ["Bass", "Lyrics"][track])
            builder.setAttribute(name, kAXValueAttribute as String, ["Bass", "Lyrics"][track])
            builder.setChildren(header, [name])
            headers.append(header)
            for (element, x, width) in [(header, 0, 200), (lanes[track], 240, 2000)] as [(AXUIElement, CGFloat, CGFloat)] {
                builder.setAttribute(element, kAXPositionAttribute as String, axPoint(x, 100 + CGFloat(track) * 40))
                builder.setAttribute(element, kAXSizeAttribute as String, axSize(width, 40))
            }
            builder.setAttribute(lanes[track], kAXRoleAttribute as String, kAXLayoutAreaRole as String)
            builder.setAttribute(lanes[track], kAXDescriptionAttribute as String, "\(track + 1)개의 ‘\(["Bass", "Lyrics"][track])’ 트랙")
        }
        builder.setChildren(rail, headers)
        builder.setChildren(content, lanes)
        builder.setChildren(window, [rail, content, browser])
        builder.setChildren(app, [bar, window])
        for region in regions { add(bar: region.bar, track: region.track, start: "") }
    }

    private func add(bar: Int, track: Int, start: String) {
        let element = builder.element(100 + next)
        next += 1
        builder.setAttribute(element, kAXRoleAttribute as String, kAXLayoutItemRole as String)
        builder.setAttribute(element, kAXDescriptionAttribute as String, "MIDI 리전")
        made.append((element, bar, track, start))
        place()
    }

    private func place() {
        for region in made {
            builder.setAttribute(region.element, kAXHelpAttribute as String,
                "리전은 \(region.bar) 마디 \(region.start)에서 시작하여 \(region.bar + 1) 마디 에서 끝납니다., MIDI 리전. ")
            builder.setAttribute(region.element, kAXPositionAttribute as String,
                axPoint(240 + CGFloat(region.bar) * 20, 108 + CGFloat(region.track) * 40))
            builder.setAttribute(region.element, kAXSizeAttribute as String, axSize(20, 24))
        }
        for (index, lane) in lanes.enumerated() { builder.setChildren(lane, made.filter { $0.track == index }.map(\.element)) }
    }

    var bars: [Int] { lock.withLock { made.map(\.bar) } }
    var actions: [String] { lock.withLock { pressed } }
    var bar: Int { lock.withLock { Int(head.prefix { $0 != "." }) ?? 0 } }
    var requestedPositions: [String] { lock.withLock { moves } }
    var playheadMovedWithMenuOpen: Bool { lock.withLock { movedIntoMenu } }
    var browserRowsWalked: Int { lock.withLock { walkedRows } }
    func stand(at position: String) { lock.withLock { head = position } }
    private var menuIsOpen: Bool { builder.makeAXRuntime().children(app).contains { CFEqual($0, menu) } }
    func play() { lock.withLock { _playing = true } }

    var playhead: AccessibilityChannel.RegionPlayhead {
        .init(position: { [self] in
            lock.withLock { _playing ? nil : head.split(separator: ".").prefix(shownParts).joined(separator: ".") }
        }, move: { [self] position in
            lock.withLock {
                moves.append(position)
                if menuIsOpen { movedIntoMenu = true }
                if takesPosition { head = position }
                return takesPosition
            }
        })
    }

    func runtime() -> AXLogicProElements.Runtime {
        builder.setAttribute(item, kAXTitleAttribute as String, isInstrument ? "MIDI 리전 생성" : "오디오 파일 추가")
        builder.setChildren(menu, [item])
        return builder.makeLogicRuntime(
            appElement: app,
            childrenHandler: { [self] element in
                if CFEqual(element, browserRow) { lock.withLock { walkedRows += 1 } }
                return nil
            },
            setAttributeHandler: nil,
            performActionHandler: { [self] element, action in
                // Logic does not answer the request for a menu while that menu is open.
                if menuIsLate, action == kAXShowMenuAction as String {
                    for _ in 0..<1000 where lock.withLock({ ticks }) < 85 { usleep(1000) }
                    lock.withLock {
                        pressed.append("menu \(lanes.firstIndex { CFEqual($0, element) } ?? -1)")
                        builder.setChildren(app, builder.makeAXRuntime().children(app) + [menu])
                    }
                    for _ in 0..<2000 where lock.withLock({ menuIsOpen }) { usleep(1000) }
                    return false
                }
                return lock.withLock {
                    var children = builder.makeAXRuntime().children(app).filter { !CFEqual($0, menu) }
                    if action == kAXShowMenuAction as String {
                        pressed.append("menu \(lanes.firstIndex { CFEqual($0, element) } ?? -1)")
                        children.append(menu)
                        if !expireAfterCreation { menuClock?.expire() }
                    } else if CFEqual(element, item) {
                        pressed.append("create")
                        if expireAfterCreation { menuClock?.expire() }
                        for region in made { builder.setAttribute(region.element, kAXSelectedAttribute as String, false) }
                        for _ in 0..<regionsPerPress {
                            let parts = head.split(separator: ".").map(String.init)
                            let start = landsOffTheBar ? "3 비트 "
                                : parts[1...] == ["1", "1", "1"] ? "" : "\(parts[1]) 비트 \(parts[2]) 디비전 "
                            add(bar: landsAt ?? Int(parts[0])!, track: 1, start: start)
                            builder.setAttribute(made[made.count - 1].element, kAXSelectedAttribute as String, true)
                        }
                    } else if CFEqual(element, menu) {
                        pressed.append("cancel")
                        if !menuTakesCancel { return true }
                    } else { return true }
                    builder.setChildren(app, children)
                    return action != kAXShowMenuAction as String
                }
            }
        )
    }

    func create(track: Int = 1, name: String = "Lyrics", bar: Int = 5, called: String? = nil) async -> [String: Any] {
        let result = await AccessibilityChannel.defaultCreateRegion(
            params: ["track": String(track), "track_name": name, "start_bar": String(bar)]
                .merging(called.map { ["name": $0] } ?? [:]) { _, new in new }, runtime: runtime(),
            playhead: playhead, selectTrack: { [self] _, _ in selection }, pause: { [self] _ in
                lock.withLock { ticks += 1 }
                if menuIsLate { try? await Task.sleep(for: .milliseconds(3)) } else { await Task.yield() }
            })
        return (try? JSONSerialization.jsonObject(with: Data(result.message.utf8))) as? [String: Any] ?? [:]
    }
}

@Suite("Issue1588 region create")
struct Issue1588RegionCreateTests {
    @Test(arguments: [false, true])
    func deadlineAtCreateOrName(afterCreation: Bool) async {
        let fake = RegionCreateFake(), clock = LateMenuClock()
        fake.menuClock = clock
        fake.expireAfterCreation = afterCreation
        let body = await OperationTraceContext.$current.withValue(clock.context) {
            await fake.create(called: "Take")
        }
        do {
            let held = body["write_attempted"] as? Bool == afterCreation
            #expect(held)
        }
        #expect(fake.actions == ["menu 1", afterCreation ? "create" : "cancel"])
        #expect(fake.bar == 20 && !fake.playheadMovedWithMenuOpen)
        if afterCreation {
            #expect(body["state"] as? String == "B")
            do {
                let held = body["name_applied"] as? Bool == false
                #expect(held)
            }
            #expect(fake.bars == [5])
        } else {
            do {
                let held = body["menu_closed"] as? Bool == true
                #expect(held)
            }
            #expect(fake.bars.isEmpty)
        }
    }

    @Test("the region is made on the asked bar of the asked track, and the playhead goes back")
    func created() async throws {
        let fake = RegionCreateFake(regions: [(bar: 4, track: 1), (bar: 5, track: 0)])
        let body = await fake.create()
        #expect(body["state"] as? String == "A", "\(body)")
        #expect(body["observed_start_bar"] as? Int == 5)
        #expect(body["observed_end_bar"] as? Int == 6)
        #expect(fake.actions == ["menu 1", "create"])
        #expect(fake.bars == [4, 5, 5])
        #expect(fake.bar == 20)
    }

    @Test("a region that lands on another bar is reported with its place, not as a success")
    func landedElsewhere() async throws {
        let fake = RegionCreateFake()
        fake.landsAt = 9
        let body = await fake.create()
        #expect(body["state"] as? String == "B", "\(body)")
        #expect(body["observed_start_bar"] as? Int == 9)
        #expect(fake.bar == 20)
    }

    @Test("a region that did not take its name is there, and the answer says so")
    func createdWithoutItsName() async throws {
        let fake = RegionCreateFake()
        let body = await fake.create(called: "First line")
        #expect(body["state"] as? String == "B", "\(body)")
        #expect(!(try #require(body["name_applied"] as? Bool)))
        #expect(body["name_error"] is String)
        #expect(body["observed_start_bar"] as? Int == 5)
        #expect(fake.bars == [5])
    }

    @Test("nothing is opened where the track, the bar or the transport is not as asked")
    func refusedBeforeTheMenu() async throws {
        let wrongName = RegionCreateFake()
        #expect(await wrongName.create(name: "Vocals")["observed_track_name"] as? String == "Lyrics")
        let taken = RegionCreateFake(regions: [(bar: 5, track: 1)])
        #expect(await taken.create()["error"] as? String == "slot_occupied")
        let playing = RegionCreateFake()
        playing.play()
        #expect(await playing.create()["error"] as? String == "unsupported_state")
        for fake in [wrongName, taken, playing] {
            #expect(fake.actions.isEmpty)
            #expect(fake.bar == 20)
        }
    }

    @Test("a track whose menu has no Create MIDI Region is refused and the menu is closed")
    func notAnInstrumentTrack() async throws {
        let fake = RegionCreateFake()
        fake.isInstrument = false
        let body = await fake.create()
        #expect(body["state"] as? String == "C", "\(body)")
        #expect(!(try #require(body["write_attempted"] as? Bool)))
        #expect(try #require(body["menu_closed"] as? Bool))
        #expect(fake.actions == ["menu 1", "cancel"])
        #expect(fake.bars.isEmpty)
        #expect(fake.bar == 20)
    }

    /// What the selection answers when the Tracks area kept the old track and the Mixer could not be used.
    @Test("nothing is made while another track may be selected")
    func trackNotSelected() async throws {
        let fake = RegionCreateFake()
        fake.selection = .success(HonestContract.encodeStateB(
            reason: .readbackMismatch, extras: ["mixer_refusal": "mixer_unavailable", "observed": 0]))
        let body = await fake.create()
        #expect(body["state"] as? String == "C", "\(body)")
        #expect(body["selection_error"] as? String == "readback_mismatch")
        #expect(fake.actions.isEmpty)
        #expect(fake.requestedPositions.isEmpty)
    }

    @Test("a playhead Logic shows as 5.1 may stand off the bar, so it is moved")
    func partlyShownPlayhead() async throws {
        let fake = RegionCreateFake()
        fake.stand(at: "5.1.3.1")
        let body = await fake.create()
        #expect(body["state"] as? String == "A", "\(body)")
        #expect(fake.requestedPositions == ["5.1.1.1"])
        #expect(body["playhead_restored_to"] as? String == "beat")

        let whole = RegionCreateFake()
        whole.shownParts = 4
        whole.stand(at: "5.1.1.1")
        #expect(await whole.create()["state"] as? String == "A")
        #expect(whole.requestedPositions.isEmpty)
    }

    @Test("a playhead that did not take the position makes no region")
    func positionNotTaken() async throws {
        let fake = RegionCreateFake()
        fake.stand(at: "5.1.3.1")
        fake.takesPosition = false
        #expect(await fake.create()["state"] as? String == "C")
        #expect(fake.actions.isEmpty)
    }

    @Test("a region that starts inside the bar is not a success")
    func landedOffTheBar() async throws {
        let fake = RegionCreateFake()
        fake.landsOffTheBar = true
        let body = await fake.create()
        #expect(body["state"] as? String == "B", "\(body)")
        #expect(!(try #require(body["observed_start_on_bar"] as? Bool)))
    }

    @Test("a start off the bar is read in the region's help", arguments: [
        ("리전은 5 마디 에서 시작하여 6 마디 에서 끝납니다., MIDI 리전. ", true),
        ("리전은 5 마디 3 비트 에서 시작하여 6 마디 3 비트 에서 끝납니다., MIDI 리전. ", false),
        ("Region starts at 5 bars and ends at 6 bars 2 beats", true),
        ("Region starts at bar 5 beat 1 division 3 and ends at bar 6", false),
        ("Region beginnt bei 5 Takte 2 Schläge und endet bei 6 Takte ", false),
        ("Spur 5", nil),
    ] as [(String, Bool?)])
    func startOnBar(help: String, expected: Bool?) {
        let onBar = AccessibilityChannel.regionStartsOnBar(help: help)
        #expect(String(describing: onBar) == String(describing: expected))
    }

    @Test("a menu that comes after the wait is cancelled before the playhead moves")
    func lateMenu() async throws {
        let fake = RegionCreateFake()
        fake.menuIsLate = true
        let body = await fake.create()
        #expect(body["state"] as? String == "C", "\(body)")
        #expect(try #require(body["menu_closed"] as? Bool))
        #expect(fake.actions == ["menu 1", "cancel"])
        #expect(!fake.playheadMovedWithMenuOpen)
        #expect(fake.bar == 20)
    }

    @Test("with a menu that stays open the playhead stays where it is")
    func menuStaysOpen() async throws {
        let fake = RegionCreateFake()
        fake.isInstrument = false
        fake.menuTakesCancel = false
        let body = await fake.create()
        #expect(!(try #require(body["menu_closed"] as? Bool)))
        #expect(!(try #require(body["playhead_restored"] as? Bool)))
        #expect(!fake.playheadMovedWithMenuOpen)
        #expect(fake.requestedPositions == ["5.1.1.1"])
    }

    @Test("the rows of an open Browser are not walked")
    func browserIsNotWalked() async throws {
        let fake = RegionCreateFake()
        #expect(await fake.create()["state"] as? String == "A")
        #expect(fake.browserRowsWalked == 0)
    }

    @Test("no new region, or two, is not a success", arguments: [0, 2])
    func notExactlyOne(count: Int) async throws {
        let fake = RegionCreateFake()
        fake.regionsPerPress = count
        let body = await fake.create()
        #expect(body["state"] as? String == "B")
        #expect(!(try #require(body["safe_to_retry"] as? Bool)))
        #expect(fake.bar == 20)
    }

    @Test("create_region validates its parameters before routing")
    func parameters() async throws {
        #expect(ChannelRouter.routingTable["region.create"] == [.accessibility])
        for params: [String: Value] in [
            ["track_name": .string("Lyrics"), "start_bar": .int(5)], ["track": .int(1), "start_bar": .int(5)],
            ["track": .int(1), "track_name": .string("Lyrics"), "start_bar": .int(0)],
            ["track": .int(1), "track_name": .string("Lyrics"), "start_bar": .int(5), "name": .string("a\nb")],
        ] {
            let result = await EditDispatcher.handle(
                command: "create_region", params: params, router: ChannelRouter(), cache: StateCache())
            let isError = try #require(result.isError)
        #expect(isError)
        }
    }
}
