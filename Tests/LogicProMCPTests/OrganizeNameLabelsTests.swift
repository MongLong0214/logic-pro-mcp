import Testing
@testable import LogicProMCP

struct OrganizeNameLabelsTests {
    typealias Group = SessionOrganizePlanner.Group
    static let labels: [String: [(String, Group?)]] = [
        "de": [("Schlagzeug", .drums), ("Gesang", .vocals), ("Klavier", .keys), ("Stimmung", nil)],
        "en": [("Backing Vocals", .vocals), ("Keyboard", .keys), ("Effects", .fx), ("Leadership", nil)],
        "es": [("Batería", .drums), ("Teclado", .keys), ("Cuerdas", .orchestral), ("Trabajo", nil)],
        "fr": [("Chœurs", .vocals), ("Clavier", .keys), ("Violoncelle", .orchestral), ("Chantier", nil)],
        "it": [("Tastiera", .keys), ("Chitarra", .guitars), ("Archi", .orchestral), ("Archivio", nil)],
        "pt-BR": [("Baixo", .bass), ("Cordas", .orchestral), ("Órgão", .keys), ("Baixou", nil)],
        "ko": [("킥 2", .drums), ("스네어", .drums), ("하이햇", .drums), ("백보컬", .vocals),
               ("키보드", .keys), ("첼로", .orchestral), ("브라스", .orchestral), ("패드", .synths),
               ("리드", .synths), ("효과음", .fx), ("EP 드럼", .drums), ("리드 보컬", .vocals), ("기타 1", nil), ("그리드", nil)],
        "ja": [("キック", .drums), ("スネア", .drums), ("ハイハット", .drums), ("コーラス", .vocals),
               ("キーボード", .keys), ("チェロ", .orchestral), ("ブラス", .orchestral), ("パッド", .synths),
               ("リード", .synths), ("効果音", .fx), ("フリード", nil)],
        "zh-Hans": [("底鼓", .drums), ("军鼓", .drums), ("踩镲", .drums), ("和声", .vocals),
                    ("键盘", .keys), ("大提琴", .orchestral), ("铜管", .orchestral), ("音垫", .synths),
                    ("主奏", .synths), ("音效", .fx), ("鼓励", nil)],
        "zh-Hant": [("底鼓", .drums), ("軍鼓", .drums), ("踩鈸", .drums), ("和聲", .vocals),
                    ("鍵盤", .keys), ("大提琴", .orchestral), ("銅管", .orchestral), ("音墊", .synths),
                    ("主奏", .synths), ("音效", .fx), ("鼓勵", nil)]
    ]

    @Test(arguments: labels.keys.sorted())
    func nameLabels(locale: String) throws {
        let rows = try #require(Self.labels[locale])
        var missing = 0
        for (name, expected) in rows {
            let result = SessionOrganizePlanner.classify(name: name, type: .audio)
            let actual: Group? = result.signal == .none ? nil : result.group
            if actual == nil { missing += 1 }
            if actual != expected { print(locale, name, actual as Any, expected as Any) }
            #expect(actual == expected, "\(locale) \(name)")
        }
        print("\(locale) unclassified \(missing)/\(rows.count)")
    }
}
