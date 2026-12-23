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
    private var made: [(element: AXUIElement, bar: Int, track: Int)] = []
    private var next = 0
    private var _bar = 20
    private var _playing = false
    private var pressed: [String] = []
    /// Where Logic puts the region; nil is the playhead. And how many it makes.
    var landsAt: Int?
    var regionsPerPress = 1
    var isInstrument = true

    init(regions: [(bar: Int, track: Int)] = []) {
        app = builder.element(1); item = builder.element(2); menu = builder.element(3)
        let window = builder.element(10), rail = builder.element(11), content = builder.element(12)
        let bar = builder.element(13)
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
        builder.setChildren(window, [rail, content])
        builder.setChildren(app, [bar, window])
        for region in regions { add(bar: region.bar, track: region.track) }
    }

    private func add(bar: Int, track: Int) {
        let element = builder.element(100 + next)
        next += 1
        builder.setAttribute(element, kAXRoleAttribute as String, kAXLayoutItemRole as String)
        builder.setAttribute(element, kAXDescriptionAttribute as String, "MIDI 리전")
        made.append((element, bar, track))
        place()
    }

    private func place() {
        for region in made {
            builder.setAttribute(region.element, kAXHelpAttribute as String,
                "리전은 \(region.bar) 마디 에서 시작하여 \(region.bar + 1) 마디 에서 끝납니다., MIDI 리전. ")
            builder.setAttribute(region.element, kAXPositionAttribute as String,
                axPoint(240 + CGFloat(region.bar) * 20, 108 + CGFloat(region.track) * 40))
            builder.setAttribute(region.element, kAXSizeAttribute as String, axSize(20, 24))
        }
        for (index, lane) in lanes.enumerated() { builder.setChildren(lane, made.filter { $0.track == index }.map(\.element)) }
    }

    var bars: [Int] { lock.withLock { made.map(\.bar) } }
    var actions: [String] { lock.withLock { pressed } }
    var bar: Int { lock.withLock { _bar } }
    func play() { lock.withLock { _playing = true } }

    var playhead: AccessibilityChannel.RegionPlayhead {
        .init(position: { [self] in lock.withLock { _playing ? nil : "\(_bar).1" } },
              move: { [self] position in lock.withLock { _bar = Int(position.prefix { $0 != "." }) ?? 0 } })
    }

    func runtime() -> AXLogicProElements.Runtime {
        builder.setAttribute(item, kAXTitleAttribute as String, isInstrument ? "MIDI 리전 생성" : "오디오 파일 추가")
        builder.setChildren(menu, [item])
        return builder.makeLogicRuntime(
            appElement: app, setAttributeHandler: nil,
            performActionHandler: { [self] element, action in
                lock.withLock {
                    var children = builder.makeAXRuntime().children(app).filter { !CFEqual($0, menu) }
                    if action == kAXShowMenuAction as String {
                        pressed.append("menu \(lanes.firstIndex { CFEqual($0, element) } ?? -1)")
                        children.append(menu)
                    } else if CFEqual(element, item) {
                        pressed.append("create")
                        for region in made { builder.setAttribute(region.element, kAXSelectedAttribute as String, false) }
                        for _ in 0..<regionsPerPress {
                            add(bar: landsAt ?? _bar, track: 1)
                            builder.setAttribute(made[made.count - 1].element, kAXSelectedAttribute as String, true)
                        }
                    } else if CFEqual(element, menu) {
                        pressed.append("cancel")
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
            playhead: playhead, selectTrack: { _, _ in true }, pause: { _ in await Task.yield() })
        return (try? JSONSerialization.jsonObject(with: Data(result.message.utf8))) as? [String: Any] ?? [:]
    }
}

@Suite("Issue1588 region create")
struct Issue1588RegionCreateTests {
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
    func parameters() async {
        #expect(ChannelRouter.routingTable["region.create"] == [.accessibility])
        for params: [String: Value] in [
            ["track_name": .string("Lyrics"), "start_bar": .int(5)], ["track": .int(1), "start_bar": .int(5)],
            ["track": .int(1), "track_name": .string("Lyrics"), "start_bar": .int(0)],
            ["track": .int(1), "track_name": .string("Lyrics"), "start_bar": .int(5), "name": .string("a\nb")],
        ] {
            let result = await EditDispatcher.handle(
                command: "create_region", params: params, router: ChannelRouter(), cache: StateCache())
            #expect(result.isError == true)
        }
    }
}
