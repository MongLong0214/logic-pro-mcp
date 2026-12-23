@preconcurrency import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

@Suite("set_tempo on Logic's own controls")
struct SetTempoDirectTests {
    /// The Tempo tab comes on but no table can be read: nothing is written and the pane is as before.
    @Test("a Tempo List that cannot be read leaves the List Editors pane and the focus as they were", arguments: [false, true], ["120.5", "130"])
    func unreadableTempoListRestoresThePane(shown: Bool, tempo: String) throws {
        let b = FakeAXRuntimeBuilder()
        let app = b.element(19_960), window = b.element(19_961), bar = b.element(19_962), slider = b.element(19_963)
        let pane = b.element(19_964), group = b.element(19_965)
        let tabs = (0..<4).map { b.element(19_966 + $0) }
        func set(_ e: AXUIElement, _ role: String, _ description: String, _ value: Any?) {
            b.setAttribute(e, kAXRoleAttribute as String, role)
            b.setAttribute(e, kAXDescriptionAttribute as String, description)
            if let value { b.setAttribute(e, kAXValueAttribute as String, value) }
        }
        b.setAttribute(app, kAXMainWindowAttribute as String, window)
        b.setAttribute(app, kAXWindowsAttribute as String, [window])
        b.setAttribute(window, kAXRoleAttribute as String, kAXWindowRole as String)
        b.setAttribute(window, kAXModalAttribute as String, false)
        b.setChildren(window, [bar, group])
        set(bar, kAXGroupRole as String, "컨트롤 막대", nil)
        b.setChildren(bar, [slider, pane])
        set(slider, kAXSliderRole as String, "템포", NSNumber(value: 120.0))
        set(pane, kAXCheckBoxRole as String, "목록 편집기", NSNumber(value: shown))
        b.setAttribute(pane, kAXIdentifierAttribute as String, "controlBar/listEditorsButton")
        set(group, kAXRadioGroupRole as String, "", nil)
        b.setChildren(group, tabs)
        for (tab, name) in zip(tabs, ["이벤트", "마커", "템포", "조표 및 박자표"]) {
            set(tab, kAXRadioButtonRole as String, name, NSNumber(value: name == "이벤트"))
        }
        // Logic moves the keyboard focus into the list when it shows it and leaves it there.
        let tracks = b.element(19_970), table = b.element(19_971)
        b.setAttribute(app, kAXFocusedWindowAttribute as String, window)
        b.setAttribute(app, kAXFocusedUIElementAttribute as String, tracks)
        final class Shown: @unchecked Sendable { var tempo = false }
        let seen = Shown()
        let runtime = b.makeLogicRuntime(appElement: app, setAttributeHandler: { element, attribute, _ in
            if element == tracks, attribute == kAXFocusedAttribute as String {
                b.setAttribute(app, kAXFocusedUIElementAttribute as String, tracks)
            }
            return true
        }, performActionHandler: { element, _ in
            if element == tabs[2] {
                seen.tempo = true
                b.setAttribute(app, kAXFocusedUIElementAttribute as String, table)
            }
            if element == pane {
                let on = (b.attributeValue(pane, kAXValueAttribute as String) as? NSNumber)?.boolValue == true
                b.setAttribute(pane, kAXValueAttribute as String, NSNumber(value: !on))
            } else if tabs.contains(element) {
                for tab in tabs { b.setAttribute(tab, kAXValueAttribute as String, NSNumber(value: tab == element)) }
            }
            return false
        })
        let result = AccessibilityChannel.Runtime.axBacked(logicRuntime: runtime).setTempo(["tempo": tempo])
        let attempted = try #require((JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any])?["write_attempted"] as? Bool)
        #expect(!attempted)
        #expect(seen.tempo)
        let eventsTabIsOn = try #require((b.attributeValue(tabs[0], kAXValueAttribute as String) as? NSNumber)?.boolValue)
        #expect(eventsTabIsOn)
        let paneIsOn = try #require((b.attributeValue(pane, kAXValueAttribute as String) as? NSNumber)?.boolValue)
        if shown { #expect(paneIsOn) } else { #expect(!paneIsOn) }
        #expect((b.attributeValue(slider, kAXValueAttribute as String) as? NSNumber)?.doubleValue == 120)
        let focus = try #require(b.attributeValue(app, kAXFocusedUIElementAttribute as String))
        #expect(CFEqual(focus as CFTypeRef, tracks), "the focus is where it was before the list was shown")
    }
}
