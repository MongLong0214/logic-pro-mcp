import Testing
@testable import LogicProMCP

@Test(arguments: [
    ("en-US", "Toggle Metronome Click"),
    ("ko-KR", "토글 메트로놈 클릭"),
    ("ja-JP", "メトロノームクリックを切り替え"),
    ("de-DE", "Metronom-Klick ein/aus"),
    ("es-ES", "Activar/desactivar Sonido del metrónomo"),
    ("fr-FR", "Activer/Désactiver Clic du métronome"),
    ("it-IT", "Attiva/disattiva Clic metronomo"),
    ("pt-BR", "Alternar Clique do metrônomo"),
    ("zh-CN", "开关节拍器咔嗒声"),
    ("zh-TW", "切換 節拍器卡嗒聲"),
])
func midiKeyCommandSearchQueryUsesTheExactPolicyCandidate(
    locale: String,
    expected: String
) throws {
    let entry = try #require(MIDIKeyCommandBindingCatalog.entries.first)
    let query = MIDIKeyCommandBindingCatalog.searchQuery(for: entry, locale: locale)

    #expect(query == expected)
    #expect(AXLocalePolicy.metronomeClickKeyCommandName.matches(query, mode: .exact))
}

@Test func midiKeyCommandSearchQueryRefusesObservedUnsupportedLocale() throws {
    let entry = try #require(MIDIKeyCommandBindingCatalog.entries.first)

    #expect(MIDIKeyCommandBindingCatalog.searchQuery(for: entry, locale: "nl-NL") == nil)
}

@Suite struct MIDIKeyCommandBindingCatalogTests {
    @Test func checkCatalogMatchesTheChannelAcrossAllLanguages() {
        let entries = MIDIKeyCommandBindingCatalog.checkEntries
        #expect(entries.count == 14)
        #expect(Set(entries.map(\.operation)).count == entries.count)
        #expect(Set(entries.map(\.cc)).count == entries.count)
        for entry in entries {
            if entry.operation.hasPrefix("region.") {
                #expect(MIDIKeyCommandsChannel.mappingTable[entry.operation] == nil)
                #expect(!MIDIKeyCommandBindingCatalog.entries.contains(entry))
                #expect(ChannelRouter.routingTable[entry.operation] == nil)
            } else {
                #expect(MIDIKeyCommandsChannel.mappingTable[entry.operation] == entry.cc)
            }
            #expect(entry.channel == 16 && entry.value == 127)
            #expect(MIDIKeyCommandBindingCatalog.searchQuery(for: entry, locale: "nl-NL") == nil)
        }
        for locale in AXLocaleValues.recordArmKeyCommandName.keys {
            let queries = entries.compactMap { MIDIKeyCommandBindingCatalog.searchQuery(for: $0, locale: locale) }
            #expect(Set(queries).count == entries.count, "\(locale)")
            #expect(!queries.contains { $0.isEmpty || $0.contains("%@") })
        }
        #expect(entries.dropLast(3).map(\.commandName) == [
            "Toggle Metronome Click", "Toggle Cycle Mode", "Undo", "Redo", "Cut", "Copy",
            "Paste", "Select All", "Split Regions/Events at Playhead Position", "Join Regions/Notes",
            "Bounce Regions/Cells in Place",
        ])
        #expect(Array(entries.suffix(3)) == [
            .init(operation: "region.toggle_loop", commandName: "Loop Regions/Cells/Folders On/Off",
                  cc: 80, channel: 16, value: 127),
            .init(operation: "region.set_start_to_playhead",
                  commandName: "Set Region/Event/Marquee Start to Playhead Position",
                  cc: 81, channel: 16, value: 127),
            .init(operation: "region.set_end_to_playhead",
                  commandName: "Set Region/Event/Marquee End to Playhead Position",
                  cc: 82, channel: 16, value: 127),
        ])
    }

    @Test func reservedRegionControllersCannotOverlapExecutableCommands() {
        for cc: UInt8 in [80, 81, 82] {
            var mapping = MIDIKeyCommandsChannel.mappingTable
            mapping["fixture.command"] = cc
            #expect(MIDIKeyCommandBindingCatalog.disagreements(with: mapping).count == 1)
        }
    }

    @Test func firstCatalogEntryMatchesTheExistingMIDITransportMapping() {
        #expect(MIDIKeyCommandBindingCatalog.entries == [
            .init(
                operation: "transport.toggle_metronome",
                commandName: "Toggle Metronome Click",
                cc: 98,
                channel: 16,
                value: 127
            )
        ])
        #expect(MIDIKeyCommandBindingCatalog.disagreements(
            with: MIDIKeyCommandsChannel.mappingTable
        ).isEmpty)
    }

    @Test func metronomeCommandLabelsAreTheExactBundleDerivedCompositions() {
        #expect(AXLocalePolicy.metronomeClickKeyCommandName.labels == [
            "Toggle Metronome Click",
            "토글 메트로놈 클릭",
            "メトロノームクリックを切り替え",
            "Metronom-Klick ein/aus",
            "Activar/desactivar Sonido del metrónomo",
            "Activer/Désactiver Clic du métronome",
            "Attiva/disattiva Clic metronomo",
            "Alternar Clique do metrônomo",
            "开关节拍器咔嗒声",
            "切換 節拍器卡嗒聲",
        ])
        #expect(AXLocalePolicy.allLabelSets.contains(
            AXLocalePolicy.metronomeClickKeyCommandName
        ))
    }

    @Test func controlSurfaceColumnLabelsAreTheExactKeyCommandsNibValues() {
        #expect(AXLocalePolicy.keyCommandsControlSurfaceColumnTitle.labels == [
            "Control Surface",
            "컨트롤 서피스",
            "コントロールサーフェス",
            "Bedienoberfläche",
            "Superficie de control",
            "Surface de contrôle",
            "Superficie di controllo",
            "Superfície de controle",
            "控制表面",
            "控制介面",
        ])
        #expect(AXLocalePolicy.allLabelSets.contains(
            AXLocalePolicy.keyCommandsControlSurfaceColumnTitle
        ))
    }

    @Test func catalogAgreementReportsMissingAndChangedMappings() {
        var changed = MIDIKeyCommandsChannel.mappingTable
        changed["transport.toggle_metronome"] = 97
        #expect(MIDIKeyCommandBindingCatalog.disagreements(with: changed) == [
            "transport.toggle_metronome: catalog=98, mapping=97",
        ])

        changed.removeValue(forKey: "transport.toggle_metronome")
        #expect(MIDIKeyCommandBindingCatalog.disagreements(with: changed) == [
            "transport.toggle_metronome: catalog=98, mapping=missing",
        ])
    }

    @Test(arguments: [
        ("CC 0 (0)", UInt8(0), UInt8(0)),
        ("CC 98 (127)", UInt8(98), UInt8(127)),
        ("CC 127 (1)", UInt8(127), UInt8(1)),
    ])
    func exactAssignmentLabelsParse(_ raw: String, cc: UInt8, value: UInt8) throws {
        let assignment = try #require(MIDIKeyCommandAssignment.parse(raw))
        #expect(assignment == .init(cc: cc, value: value))
    }

    @Test(arguments: [
        "1",
        "CC 98",
        "CC 98 (127) extra",
        " CC 98 (127)",
        "CC 128 (127)",
        "CC 98 (128)",
        "CC -1 (127)",
    ])
    func provisionalMalformedAndOutOfRangeLabelsDoNotParse(_ raw: String) {
        #expect(MIDIKeyCommandAssignment.parse(raw) == nil)
    }

    @Test func AMatchingPreexistingLabelDoesNotProveTheOwnedPortOrBecomeReady() {
        let entry = MIDIKeyCommandBindingCatalog.entries[0]
        #expect(MIDIKeyCommandBindingCatalog.observe(
            rawLabel: "CC 98 (127)",
            expected: entry
        ) == .matchingLabelUnverifiedSource(.init(cc: 98, value: 127)))
    }

    @Test func EmptyProvisionalConflictingAndUnreadableRowsStayDistinct() {
        let entry = MIDIKeyCommandBindingCatalog.entries[0]
        #expect(MIDIKeyCommandBindingCatalog.observe(rawLabel: "", expected: entry) == .missing)
        #expect(MIDIKeyCommandBindingCatalog.observe(rawLabel: "1", expected: entry)
            == .provisional(raw: "1"))
        #expect(MIDIKeyCommandBindingCatalog.observe(rawLabel: "2", expected: entry)
            == .otherSurfaceAssignment(raw: "2", count: 2))
        #expect(MIDIKeyCommandBindingCatalog.observe(rawLabel: "8", expected: entry)
            == .otherSurfaceAssignment(raw: "8", count: 8))
        #expect(MIDIKeyCommandBindingCatalog.observe(rawLabel: "0", expected: entry)
            == .unreadable(raw: "0"))
        #expect(MIDIKeyCommandBindingCatalog.observe(rawLabel: "CC 99 (127)", expected: entry)
            == .conflicting(.init(cc: 99, value: 127)))
        #expect(MIDIKeyCommandBindingCatalog.observe(rawLabel: "CC 98 (126)", expected: entry)
            == .conflicting(.init(cc: 98, value: 126)))
        #expect(MIDIKeyCommandBindingCatalog.observe(rawLabel: "Other", expected: entry)
            == .unreadable(raw: "Other"))
        #expect(MIDIKeyCommandBindingCatalog.observe(rawLabel: nil, expected: entry)
            == .unreadable(raw: nil))
    }

    // Default install (AX, ko): the control-surface column lists the MCU preset's assignments.
    @Test func otherSurfaceAssignmentsFromADefaultInstallAreTheirOwnState() {
        let entry = MIDIKeyCommandBindingCatalog.entries[0]
        func observe(_ raw: String) -> MIDIKeyCommandBindingObservation {
            MIDIKeyCommandBindingCatalog.observe(rawLabel: raw, expected: entry)
        }
        #expect(observe("Click (+6)") == .otherSurfaceAssignment(raw: "Click (+6)", count: 7))
        #expect(observe("Record (+6)") == .otherSurfaceAssignment(raw: "Record (+6)", count: 7))
        #expect(observe("User Switch B") == .otherSurfaceAssignment(raw: "User Switch B", count: 1))
        #expect(observe("CC 98 (127) (+6)") == .matchingLabelUnverifiedSource(.init(cc: 98, value: 127)))
        #expect(observe("CC 99 (127) (+6)") == .conflicting(.init(cc: 99, value: 127)))
        for raw in ["User Switch", "User Switch b", "Click (+0)", "Click (+x)", " (+6)", "Click"] {
            #expect(observe(raw) == .unreadable(raw: raw), "\(raw)")
        }
    }
}
