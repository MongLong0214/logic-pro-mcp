@preconcurrency import ApplicationServices
import Testing
@testable import LogicProMCP

/// Italian, Portuguese and Traditional Chinese Logic publishes no help (#1697). The children are those of a strip and of
/// the Compressor's window, read in English and Italian on 2027-01-01.
@Suite("Controls that are found without their help")
struct ControlsWithoutHelpTests {
    private typealias Row = (role: String, name: String, value: String?, help: String)

    private func element(_ rows: [Row], in b: FakeAXRuntimeBuilder) -> (AXUIElement, [AXUIElement]) {
        let parent = b.element(1)
        let children = rows.enumerated().map { index, row in
            let child = b.element(10 + index)
            b.setRole(child, row.role)
            b.setAttribute(child, kAXDescriptionAttribute as String, row.name)
            b.setAttribute(child, kAXHelpAttribute as String, row.help)
            if let value = row.value { b.setAttribute(child, kAXValueAttribute as String, value) }
            return child
        }
        b.setChildren(parent, children)
        return (parent, children)
    }

    private func strip(eq: String, meter: String, setting: String, help: [String] = ["", "", "", ""], after: [Row] = []) -> [Row] {
        [("AXButton", "slot", nil, help[0]), ("AXButton", eq, nil, help[1]), ("AXButton", meter, nil, help[2]),
         ("AXButton", setting, nil, help[3])] + after
    }

    @Test func theSettingIsReadWithAndWithoutHelp() {
        func setting(_ rows: [Row]) -> String? {
            let b = FakeAXRuntimeBuilder()
            return PatchBrowser.setting(of: element(rows, in: b).0, runtime: b.makeAXRuntime())
        }
        #expect(setting(strip(eq: "EQ", meter: "gain reduction meter", setting: "Deluxe Classic",
                              help: ["Audio Effect slot.", "EQ display.", "Gain reduction meter.", "Setting button. Load and save"])) == "Deluxe Classic")
        #expect(setting(strip(eq: "EQ", meter: "misuratore riduzione guadagno", setting: "Deluxe Classic")) == "Deluxe Classic")
        #expect(setting(strip(eq: "Equalizador", meter: "medidor de redução de ganho", setting: "ajuste")) == "ajuste")
        #expect(setting(strip(eq: "等化器", meter: "增益減弱測量計", setting: "設定",
                              after: [("AXButton", "資料庫指示器, Deluxe Classic", nil, "")])) == "設定")
        // Two buttons that could be it, or no EQ to count from: nothing is guessed.
        #expect(setting(strip(eq: "EQ", meter: "something new", setting: "Deluxe Classic")) == nil)
        #expect(setting(strip(eq: "altro", meter: "misuratore riduzione guadagno", setting: "Deluxe Classic")) == nil)
    }

    @Test func theSideChainPopUpIsFoundByItsCaptionInEveryLanguage() throws {
        for caption in ["Side Chain:", "사이드 체인:", "サイドチェーン:", "Sidechain:", "Cadena lateral:", "Side Chain\u{A0}:",
                        "Catena laterale:", "Side chain:", "侧链：", "側鏈："] {
            let b = FakeAXRuntimeBuilder()
            let (window, children) = element([
                ("AXStaticText", "", "Vista:", ""), ("AXPopUpButton", "", "Interno", ""), ("AXStaticText", "", caption, ""),
                ("AXPopUpButton", "", "Preset di default", ""), ("AXStaticText", "", "Compressor", "")], in: b)
            let found = try #require(AccessibilityChannel.sideChainPopUp(in: window, runtime: b.makeAXRuntime()), "\(caption)")
            #expect(CFEqual(found, children[1]), "\(caption)")
        }
    }

    @Test func theSideChainPopUpIsFoundByItsHelpWhereThereIsOne() throws {
        let b = FakeAXRuntimeBuilder()
        let (window, children) = element([
            ("AXPopUpButton", "", "Default Preset", ""), ("AXPopUpButton", "", "Internal", "Side Chain pop-up menu. Choose a side chain source."),
            ("AXStaticText", "", "Side Chain:", "")], in: b)
        let found = try #require(AccessibilityChannel.sideChainPopUp(in: window, runtime: b.makeAXRuntime()))
        #expect(CFEqual(found, children[1]))
    }

    @Test func aWindowWithoutSideChainHasNoPopUp() {
        let b = FakeAXRuntimeBuilder()
        let (window, _) = element([("AXPopUpButton", "", "Preset di default", ""), ("AXStaticText", "", "Channel EQ", "")], in: b)
        #expect(AccessibilityChannel.sideChainPopUp(in: window, runtime: b.makeAXRuntime()) == nil)
    }
}
