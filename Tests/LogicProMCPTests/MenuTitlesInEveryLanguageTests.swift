import ApplicationServices
import Testing
@testable import LogicProMCP

/// Whole menu titles a write depends on, as Logic 13.0 (7801) ships them. Until 2026-12-25 the Send
/// menu was known in English and Korean only, Beats was missing in ja and zh-CN, and the Marker List
/// window in de, es, it and pt.
@Suite("Menu and window titles in all ten languages")
struct MenuTitlesInEveryLanguageTests {
    typealias Channel = AccessibilityChannel

    @Test(arguments: [
        ("en", "Post Pan", "Post Fader", "Pre Fader", "Independent Pan", "No Send"),
        ("ko", "포스트 패닝", "포스트 페이더", "프리 페이더", "독립 패닝", "센드 없음"),
        ("ja", "ポストパン", "ポストフェーダー", "プリフェーダー", "インディペンデントパン", "センド解除"),
        ("de", "Post-Pan", "Post-Fader", "Pre-Fader", "Unabhängiger Pan", "Kein Send"),
        ("es", "Post-panorámica", "Post-fader", "Pre-fader", "Panorámica independiente", "Sin envío"),
        ("fr", "Post-balance", "Post-fader", "Pré-fader", "Panoramique indépendant", "Pas d’envoi"),
        ("it", "Post panning", "Post-fader", "Pre-fader", "Panning indipendente", "Nessuna mandata"),
        ("pt", "Pós-pan", "Pós-fader", "Pré-fader", "Pan Independente", "Sem Send"),
        ("zh_CN", "后声像", "推子后", "推子前", "独立声像", "没有发送"),
        ("zh_TW", "後置聲像", "後推子", "前推子", "獨立聲像", "無傳送"),
    ])
    func sendMenu(_ row: (String, String, String, String, String, String)) {
        #expect(Channel.SendMode.fromMenuTitle(row.1) == .postPan, "\(row.0)")
        #expect(Channel.SendMode.fromMenuTitle(row.2) == .postFader, "\(row.0)")
        #expect(Channel.SendMode.fromMenuTitle(row.3) == .preFader, "\(row.0)")
        #expect(Channel.SendMode.isIndependentPanTitle(row.4), "\(row.0)")
        #expect(Channel.isSendRemovalTitle(row.5), "\(row.0)")
        #expect(Channel.SendMode.fromMenuTitle(row.5) == nil, "\(row.0)")
    }

    @Test(arguments: ["EQ", "Ecualizador", "ÉG", "Equalizador", "均衡器", "等化器"])
    func eqButtonFollowsItsInsert(_ name: String) {
        #expect(AXLocalePolicy.mixerEQButton.matches(name, mode: .exactStrict))
    }

    @Test(arguments: [("Root Note, C", "Root Note"), ("ルートノート、C", "ルートノート"), ("根音符，C", "根音符"), ("根音，C", "根音")])
    func chordEditorButton(_ row: (String, String)) {
        #expect(AccessibilityChannel.chordListParts(row.0) == [row.1, "C"])
        #expect(AXLocalePolicy.chordEditorRootNote.matches(row.1))
    }

    @Test(arguments: [AXLocalePolicy.MatchMode.exact, .exactStrict])
    func aNoBreakSpaceNamesTheSameItem(_ mode: AXLocalePolicy.MatchMode) {
        let export = AXLocalePolicy.allMIDITracksAsMIDIFileMenuItem
        #expect(export.matches("Alle MIDI-Spuren als MIDI-Datei …", mode: mode))
        #expect(export.matches("Alle MIDI-Spuren als MIDI-Datei\u{A0}…", mode: mode))
        #expect(!export.matches("Auswahl als MIDI-Datei …", mode: mode))
    }

    @Test(arguments: ["Marker List", "마커 목록", "マーカーリスト", "Marker-Liste", "Lista de marcadores", "Lista marcadores",
                      "Liste des marqueurs", "Elenco marcatori", "Lista de Marcadores", "标记列表", "標記列表"])
    func markerListWindow(_ title: String) {
        #expect(AXLocalePolicy.markerListWindowSuffixes.contains { "Song.logicx - \(title)".hasSuffix($0) })
    }

    @Test(arguments: [
        ("Beats", "Beats & Project"), ("비트", "비트 및 프로젝트"), ("ビート", "ビートとプロジェクト"),
        ("Beats", "Beats & Projekt"), ("Tiempos", "Tiempos y proyecto"), ("Temps", "Temps et projet"),
        ("Battiti", "Battute e progetto"), ("Batidas", "Batidas e Projeto"), ("节拍", "节拍与项目"),
        ("節拍", "節拍和計畫案"),
    ])
    func beatsDisplayMode(_ titles: (String, String)) {
        #expect(ControlBarDisplayMode.isBeatsMode(titles.0))
        #expect(!ControlBarDisplayMode.isBeatsMode(titles.1))
    }

    @Test(arguments: [
        ("en", "send button"),
        ("ko", "보내기 버튼"),
        ("ja", "センドボタン"),
        ("de", "Taste „Send“"),
        ("es", "botón Enviar"),
        ("fr", "bouton envoyer"),
        ("it", "pulsante invia"),
        ("pt", "botão send"),
        ("zh_CN", "发送按钮"),
        ("zh_TW", "傳送按鈕")
    ])
    func offscreenSendHasNoBypassReading(_ row: (String, String)) throws {
        let ax = FakeAXRuntimeBuilder()
        let group = ax.element(1), check = ax.element(2), list = ax.element(3)
        ax.setRole(group, kAXGroupRole as String)
        ax.setRole(check, kAXCheckBoxRole as String)
        ax.setRole(list, kAXButtonRole as String)
        ax.setChildren(group, [check, list])
        ax.setAttribute(group, kAXDescriptionAttribute as String, row.1)
        for bit in [0, 1] {
            ax.setAttribute(check, kAXValueAttribute as String, bit)
            #expect(AXLogicProElements.observedSendBypass(group: group, control: check,
                runtime: ax.makeAXRuntime()) == nil, "\(row.0)")
        }
        ax.setAttribute(group, kAXDescriptionAttribute as String, "Bus 1")
        let bypass = try #require(AXLogicProElements.observedSendBypass(group: group, control: check, runtime: ax.makeAXRuntime()))
        #expect(bypass)
    }

    @Test(arguments: [
        ("en", "GM Device", "External MIDI"),
        ("ko", "GM 기기", "외부 MIDI"),
        ("ja", "GMデバイス", "外部MIDI"),
        ("de", "GM-Gerät", "Externes MIDI"),
        ("es", "Dispositivo GM", "MIDI externo"),
        ("fr", "Appareil GM", "MIDI externe"),
        ("it", "Dispositivo GM", "MIDI esterno"),
        ("pt", "Dispositivo GM", "MIDI Externo"),
        ("zh_CN", "通用 MIDI 设备", "外部 MIDI"),
        ("zh_TW", "GM 裝置", "外部 MIDI")
    ])
    func importedNamesAndNumberedDeviceType(_ row: (String, String, String)) {
        let name = row.1 + " 5"
        #expect(Channel.gmDeviceLanesAmongNewTracks(
            names: [name, "MIDI Bass", name, row.2], beforeCount: 1) == [name, row.2], "\(row.0)")

        let ax = FakeAXRuntimeBuilder()
        let header = ax.element(1), field = ax.element(2), icon = ax.element(3)
        ax.setChildren(header, [field, icon])
        ax.setRole(field, kAXStaticTextRole as String)
        ax.setAttribute(field, kAXValueAttribute as String, name)
        ax.setAttribute(icon, kAXDescriptionAttribute as String, "Audio Channel Strip")
        let track = AXValueExtractors.extractTrackState(from: header, index: 0, runtime: ax.makeAXRuntime())
        #expect(track.type == .externalMIDI, "\(row.0)")
        ax.setAttribute(field, kAXValueAttribute as String, name + " scratch")
        let renamed = AXValueExtractors.extractTrackState(from: header, index: 0, runtime: ax.makeAXRuntime())
        #expect(renamed.type != .externalMIDI)
    }

    @Test(arguments: [
        ("en", "5 bars", "3 beats", "2 divisions", "121 ticks"),
        ("ko", "5마디", "3개의 비트", "2개의 디비전", "121번의 틱"),
        ("ja", "5小節", "3拍", "2ディビジョン", "121ティック"),
        ("de", "5 Takte", "3 Beats", "2 Rasterwerte", "121 Ticks"),
        ("es", "5\u{A0}compases", "3\u{A0}tiempos", "2\u{A0}divisiones", "121\u{A0}tics"),
        ("fr", "5 mesures", "3 temps", "2 divisions", "121\u{A0}tics"),
        ("it", "5 misure", "3 battiti", "2 divisioni", "121 tick"),
        ("pt", "5 compassos", "3 batidas", "2 divisões", "121 ticks"),
        ("zh_CN", "5 小节", "3 个节拍", "2 个等份", "121 个 Tick"),
        ("zh_TW", "5 小節", "3 拍", "2 細分", "121 個 Tick")
    ])
    func chordPositions(_ row: (String, String, String, String, String)) {
        let start = "\(row.1) \(row.2) \(row.3) \(row.4)"
        let expected = Channel.ChordStart(bar: 5, beat: 3, remainder: "2.121")
        #expect(Channel.chordStart(fromHelp: start) == expected, "\(row.0)")
        #expect(Channel.chordStart(fromHelp: "\(row.1) 3 mystery") == nil)
        #expect(Channel.chordStart(fromHelp: "\(row.1) 3 beatless") == nil)
        #expect(Channel.chordStart(fromHelp: "\(row.1) \(row.1) \(row.2)") == .init(bar: 5, beat: 1))
        #expect(Channel.chordStarts(of: ["c minor 7", "c minor"],
            inHelp: "c minor 7 \(start), c minor \(row.1)") == [expected, .init(bar: 5, beat: 1)], "\(row.0)")
    }

    @Test(arguments: [
        ("en", "Requires 582KB of free storage space  (Time 0:02)"),
        ("ko", "582KB의 여유 저장 공간 필요(재생 시간 0:02)"),
        ("ja", "ストレージの空き領域が582KB必要です（時間0:02）"),
        ("de", "Erfordert 582KB freien Speicherplatz. (Zeit 0:02)"),
        ("es", "Requiere 582KB de espacio de almacenamiento disponible (Duración: 0:02)."),
        ("fr", "Requiert 582KB d’espace de stockage disponible (durée 0\u{A0}:02)"),
        ("it", "Richiede 582KB di spazio libero (durata 0:02)"),
        ("pt", "Requer 582KB de espaço livre no armazenamento (tempo 0:02)"),
        ("zh_CN", "需要 582KB 可用储存空间（时间 0:02）"),
        ("zh_TW", "需要 582KB 的可用儲存空間（時間 0:02）")
    ])
    func bouncePlayingTime(_ row: (String, String)) {
        #expect(BounceSettings.seconds(in: row.1) == 2, "\(row.0)")
    }
}
