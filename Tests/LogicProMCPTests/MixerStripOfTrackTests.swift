@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// A track index names the track, not the strip at that position. All view with an Aux between two
/// tracks: tracks Audio 1, Audio 2; strips Audio 1, Aux 1, Audio 2.
@Suite("A track index means the track's own Mixer strip")
struct MixerStripOfTrackTests {
    private final class Fixture: @unchecked Sendable {
        let b = FakeAXRuntimeBuilder()
        let app: AXUIElement, window: AXUIElement, mixer: AXUIElement
        private(set) var strips: [AXUIElement] = []
        private var nextID = 77_000

        init(tracks: [String] = ["Audio 1", "Audio 2"], strips names: [String] = ["Audio 1", "Aux 1", "Audio 2"],
             outputs: [String] = ["Bus 2", "Stereo Output", "Bus 3"]) {
            app = b.element(76_000); window = b.element(76_001); mixer = b.element(76_002)
            let rail = make(kAXGroupRole as String, "트랙 헤더")
            b.setChildren(rail, tracks.map { make(kAXLayoutItemRole as String, "1개의 ‘\($0)’ 트랙") })
            b.setRole(mixer, kAXLayoutAreaRole as String)
            b.setAttribute(mixer, kAXDescriptionAttribute as String, "Mixer")
            for (index, name) in names.enumerated() {
                let strip = make(kAXLayoutItemRole as String, name)
                strips.append(strip)
                set(index, name: name, output: outputs[index], plugin: "Compressor")
            }
            b.setChildren(mixer, strips)
            b.setRole(window, kAXWindowRole as String)
            b.setAttribute(window, kAXDocumentAttribute as String, "file:///tmp/Strip.logicx")
            b.setChildren(window, [rail, mixer])
            b.setAttribute(app, kAXMainWindowAttribute as String, window)
            b.setAttribute(app, kAXWindowsAttribute as String, [window])
        }

        private func make(_ role: String, _ description: String? = nil) -> AXUIElement {
            nextID += 1
            let element = b.element(nextID)
            b.setRole(element, role)
            if let description { b.setAttribute(element, kAXDescriptionAttribute as String, description) }
            return element
        }

        /// Name, output slot, and one occupied and one empty insert row (or two occupied ones).
        func set(_ index: Int, name: String, output: String, plugin: String?, second: String? = nil) {
            let field = make(kAXTextFieldRole as String, "이름")
            b.setAttribute(field, kAXValueAttribute as String, name)
            let out = make(kAXButtonRole as String, output)
            b.setAttribute(out, kAXHelpAttribute as String, "Output slot. Click and hold to choose the channel strip output.")
            let rows = [plugin, second].enumerated().map { row, plugin -> AXUIElement in
                let slot: AXUIElement
                if let plugin {
                    slot = make(kAXGroupRole as String, plugin)
                    let bypass = make(kAXCheckBoxRole as String, "Bypass"), menu = make(kAXButtonRole as String, "List")
                    b.setAttribute(bypass, kAXValueAttribute as String, 0)
                    b.setActionNames(menu, [kAXPressAction as String, kAXShowMenuAction as String])
                    b.setChildren(slot, [bypass, make(kAXButtonRole as String, "Open"), menu])
                } else {
                    slot = make(kAXButtonRole as String, "Audio Plugin")
                    b.setAttribute(slot, kAXHelpAttribute as String, "Audio effect slot. Insert an audio effect.")
                }
                b.setAttribute(slot, kAXPositionAttribute as String, axPoint(100, 300 + CGFloat(row) * 20))
                b.setAttribute(slot, kAXSizeAttribute as String, axSize(58, 16))
                return slot
            }
            for element in [field, out] + rows { owner[b.elementID(element)] = index }
            b.setChildren(strips[index], [field, out] + rows)
        }

        var runtime: AXLogicProElements.Runtime { b.makeLogicRuntime(appElement: app) }
        /// The slot of the third strip opens Logic's plug-in menu. Every press works, and is answered
        /// with an error, as AX does for menu presses on Logic 13.
        func runtimeWithMenu(leaf: String = "Mono", presses: MutableBox<[String]>) throws -> AXLogicProElements.Runtime {
            func item(_ title: String, _ children: [AXUIElement] = []) -> AXUIElement {
                let item = make(kAXMenuItemRole as String)
                b.setAttribute(item, kAXTitleAttribute as String, title)
                if !children.isEmpty {
                    let menu = make(kAXMenuRole as String)
                    b.setChildren(menu, children)
                    b.setChildren(item, [menu])
                }
                return item
            }
            func category(_ name: String) throws -> AXUIElement {
                let paths = try #require(AccessibilityChannel.pluginInsertSpec(named: name)).menuPaths
                let path = try #require(paths.first { $0.count > 2 })
                return item(path[0], [item(path[1], [item(leaf)])])
            }
            let menu = make(kAXMenuRole as String)
            b.setChildren(menu, [item("No Plug-in"), try category("Gain"), try category("Compressor"), item("Audio Units")])
            return b.makeLogicRuntime(appElement: app, setAttributeHandler: nil, performActionHandler: { [self] element, _ in
                let title = b.attributeValue(element, kAXTitleAttribute as String) as? String
                presses.value.append(title ?? "slot")
                b.setChildren(app, title == nil ? [menu] : [])
                switch title {
                case "No Plug-in": set(2, name: "Audio 2", output: "Bus 3", plugin: nil)
                case leaf: set(2, name: "Audio 2", output: "Bus 3", plugin: "Compressor", second: "Gain")
                default: break
                }
                return false
            })
        }
        /// Every strip an element ever belonged to, so a press is found after its strip was redrawn.
        private var owner: [Int: Int] = [:]
        var pressedStrips: [Int] { b.actionCalls.compactMap { owner[$0.elementID] } }
        /// Channel Strip Components without Track Name, or a name that did not read.
        func hideName(of index: Int) {
            b.setChildren(strips[index], Array(b.makeAXRuntime().children(strips[index]).dropFirst()))
        }
    }

    private func object(_ result: ChannelResult) throws -> [String: Any] {
        try #require(sharedJSONObject(result.message))
    }

    private func insert(_ f: Fixture, params: [String: String] = ["track": "1"], landsOn strip: Int = 2) async throws -> [String: Any] {
        try object(await AccessibilityChannel.defaultInsertPlugin(
            params: params.merging(["plugin_name": "Gain"]) { $1 }, runtime: f.runtime,
            selectPlugin: { _, _, _, _ in
                f.set(strip, name: strip == 1 ? "Aux 1" : "Audio 2", output: strip == 1 ? "Stereo Output" : "Bus 3", plugin: "Compressor", second: "Gain")
                return .selected(.pressed(leaf: "Mono"))
            }, readbackTimeoutMs: 50))
    }

    @Test func insertGoesToTheTracksOwnStripPastAnAux() async throws {
        let f = Fixture()
        let r = try await insert(f)
        #expect(r["state"] as? String == "A")
        #expect(r["track"] as? Int == 1)
        #expect(r["mixer_strip_index"] as? Int == 2)
        #expect(f.pressedStrips == [2])
        let inverse = try #require((r["inverse"] as? [String: Any])?["params"] as? [String: Any])
        #expect(inverse["track"] as? Int == 1)
    }

    @Test func removeEmptiesTheTracksOwnStripPastAnAux() async throws {
        let f = Fixture()
        let r = try object(await AccessibilityChannel.defaultRemovePlugin(
            params: ["track": "1", "slot": "0", "plugin_name": "Compressor"], runtime: f.runtime,
            openMenu: { button, _ in
                let ax = f.b.makeAXRuntime()
                #expect(ax.children(f.strips[2]).contains { ax.children($0).contains { CFEqual($0, button) } })
                return true
            },
            pressNoPlugin: { _, _ in f.set(2, name: "Audio 2", output: "Bus 3", plugin: nil); return true },
            readbackTimeoutMs: 50))
        #expect(r["state"] as? String == "A")
        #expect(r["mixer_strip_index"] as? Int == 2)
    }

    @Test func outputIsReadOnTheTracksOwnStripPastAnAux() async throws {
        let f = Fixture()
        let r = try object(await AccessibilityChannel.setOutputVerified(
            params: ["index": "1", "destination": "bus:3"], runtime: f.runtime, timing: .immediate))
        #expect(r["state"] as? String == "A")
        #expect(r["mixer_strip_index"] as? Int == 2)
        #expect(f.b.actionCalls.isEmpty)
    }

    @Test(arguments: [["Audio 1", "Audio 1"], ["Audio 1", "Hidden"]])
    func aTrackWhoseStripIsNotProvedIsRefusedWithNothingPressed(_ tracks: [String]) async throws {
        let f = Fixture(tracks: tracks)
        for r in [
            try await insert(f),
            try object(await AccessibilityChannel.defaultRemovePlugin(
                params: ["track": "1", "slot": "0", "plugin_name": "Compressor"], runtime: f.runtime)),
            try object(await AccessibilityChannel.setOutputVerified(
                params: ["index": "1", "destination": "stereo_output"], runtime: f.runtime, timing: .immediate)),
        ] {
            #expect(r["state"] as? String == "C")
            #expect(r["strip_unproved_reason"] as? String == (tracks[1] == "Hidden" ? "strip_name_not_unique" : "arrange_name_ambiguous"))
        }
        #expect(f.b.actionCalls.isEmpty)
    }

    /// The user can hide the Track Name in the Mixer. Then no strip is shown to be the track's.
    @Test func aStripWhoseNameIsHiddenIsRefusedForEveryTrackIndex() async throws {
        let f = Fixture()
        f.hideName(of: 1)
        for r in [
            try await insert(f),
            try object(await AccessibilityChannel.defaultRemovePlugin(
                params: ["track": "1", "slot": "0", "plugin_name": "Compressor"], runtime: f.runtime)),
            try object(await AccessibilityChannel.setOutputVerified(
                params: ["index": "1", "destination": "stereo_output"], runtime: f.runtime, timing: .immediate)),
        ] {
            #expect(r["state"] as? String == "C")
            #expect(r["strip_unproved_reason"] as? String == "strip_name_unavailable")
        }
        #expect(f.b.actionCalls.isEmpty)
    }

    @Test func aStripReferenceAddressesAnAuxThatHasNoTrack() async throws {
        let f = Fixture()
        let aux = AXMixerStripBinding.Binding(window: f.window, mixer: f.mixer, strip: f.strips[1],
                                              document: "file:///tmp/Strip.logicx")
        let r = try await AXMixerStripBinding.$current.withValue(aux) { try await insert(f, params: [:], landsOn: 1) }
        #expect(r["state"] as? String == "A")
        #expect(r["mixer_strip_index"] as? Int == 1)
        #expect(f.pressedStrips == [1])
        #expect(r["inverse"] == nil)
    }

    /// A press answered with an error used to be reported as not made, and the next path was pressed.
    @Test func insertPressesOneMenuEntryAndTheStripDecides() async throws {
        let f = Fixture(), presses = MutableBox<[String]>([])
        let r = try object(await AccessibilityChannel.defaultInsertPlugin(
            params: ["track": "1", "plugin_name": "Gain"], runtime: f.runtimeWithMenu(presses: presses),
            readbackTimeoutMs: 50))
        #expect(r["state"] as? String == "A")
        #expect(presses.value == ["slot", "Mono"])
    }

    @Test func removePressesNoPluginOnceAndTheStripDecides() async throws {
        let f = Fixture(), presses = MutableBox<[String]>([])
        let r = try object(await AccessibilityChannel.defaultRemovePlugin(
            params: ["track": "1", "slot": "0", "plugin_name": "Compressor"], runtime: f.runtimeWithMenu(presses: presses),
            readbackTimeoutMs: 50))
        #expect(r["state"] as? String == "A")
        #expect(presses.value == ["slot", "No Plug-in"])
    }
}
