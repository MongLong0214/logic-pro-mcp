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
}
