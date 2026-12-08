import Foundation
import Testing

@testable import LogicProMCP

/// #1708 — `insert_plugin` `configuration` is locale-independent. Measured on Logic 13.0 (7801)
/// ko-KR: a mono strip's format submenu offers `["모노"]`, and `configuration: "mono"` refused
/// with `ax_write_failed` because the request was compared to the menu titles literally.
/// The per-locale titles below are the ones ui-labels.json carries for the four format rows
/// (Apple's Localizable.strings `Stereo`, `Mono`, `Mono->Stereo`, `Dual Mono`).
@Suite("#1708 plug-in configuration resolves in every locale")
struct Issue1708PluginConfigurationLocaleTests {
    struct Row: Sendable, CustomStringConvertible {
        let locale: String
        let stereo: String
        let mono: String
        let monoToStereo: String
        let dualMono: String
        var description: String { locale }
    }

    static let rows: [Row] = [
        Row(locale: "en-US", stereo: "Stereo", mono: "Mono", monoToStereo: "Mono->Stereo", dualMono: "Dual Mono"),
        Row(locale: "ko-KR", stereo: "스테레오", mono: "모노", monoToStereo: "모노->스테레오", dualMono: "듀얼 모노"),
        Row(locale: "ja-JP", stereo: "ステレオ", mono: "モノラル", monoToStereo: "モノラル->ステレオ", dualMono: "デュアルモノ"),
        Row(locale: "de-DE", stereo: "Stereo", mono: "Mono", monoToStereo: "Mono->Stereo", dualMono: "Monokanäle"),
        Row(locale: "es-ES", stereo: "Estéreo", mono: "Mono", monoToStereo: "Mono->Estéreo", dualMono: "Mono dual"),
        Row(locale: "fr-FR", stereo: "Stéréo", mono: "Mono", monoToStereo: "Mono->Stéréo", dualMono: "Mono dual"),
        Row(locale: "it-IT", stereo: "Stereo", mono: "Mono", monoToStereo: "Mono->Stereo", dualMono: "Dual Mono"),
        Row(locale: "pt-BR", stereo: "Estéreo", mono: "Mono", monoToStereo: "Mono->Estéreo", dualMono: "Mono dual"),
        Row(locale: "zh-CN", stereo: "立体声", mono: "单声道", monoToStereo: "单声道->立体声", dualMono: "双单声道"),
        Row(locale: "zh-TW", stereo: "立體聲", mono: "單聲道", monoToStereo: "單聲道->立體聲", dualMono: "雙單聲道"),
    ]

    private func choose(_ requested: String, _ offered: [String]) -> String? {
        AccessibilityChannel.leafChoice(preferred: "Stereo", offered: offered, requested: requested)
    }

    @Test("locale-independent values pick the strip's localized item", arguments: rows)
    func canonicalValues(row: Row) {
        let mono = [row.mono, row.monoToStereo]
        #expect(choose("mono", mono) == row.mono)
        #expect(choose("Mono", mono) == row.mono)
        #expect(choose("mono->stereo", mono) == row.monoToStereo)
        #expect(choose("mono", [row.mono]) == row.mono)
        let stereo = [row.stereo, row.dualMono]
        #expect(choose("stereo", stereo) == row.stereo)
        #expect(choose("dual mono", stereo) == row.dualMono)
    }

    @Test("the localized label is still accepted", arguments: rows)
    func localizedLabels(row: Row) {
        #expect(choose(row.mono, [row.mono, row.monoToStereo]) == row.mono)
        #expect(choose(row.dualMono, [row.stereo, row.dualMono]) == row.dualMono)
    }

    @Test("a configuration the strip lacks still fails closed", arguments: rows)
    func lackingConfigurationRefuses(row: Row) {
        #expect(choose("stereo", [row.mono]) == nil)
        #expect(choose("dual mono", [row.mono, row.monoToStereo]) == nil)
        // A prefix matcher would take these: `mono` names Mono, not Mono->Stereo or Mono dual.
        #expect(choose("mono", [row.monoToStereo]) == nil)
        #expect(choose("mono", [row.dualMono]) == nil)
    }

    @Test("an exact offered title wins over format-set resolution")
    func exactTitleWins() {
        #expect(choose("Monokanäle", ["Dual Mono", "Monokanäle"]) == "Monokanäle")
    }
}
