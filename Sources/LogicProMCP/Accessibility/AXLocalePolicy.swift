import ApplicationServices
import Foundation
import os

/// Central policy for unavoidable Logic UI text matching.
///
/// Callers should prefer AX structure, identifiers, roles, geometry, selected
/// state, and post-write readback. Use these label sets only where Logic exposes
/// no stable non-localized AX handle, and keep State A gated by independent
/// readback on write paths.
enum AXLocalePolicy {
    // Logic 13.0, docs/observations/2026-12-12-*-arrange-track_headers-census.json.
    // Only the measured global switch identifies the legend when Hide is absent (LB-99).
    static let globalTrackSwitches: Set<String> = [
        "Show/Hide Global Tracks", "글로벌 트랙 보기/가리기", "グローバルトラックを表示/非表示",
        "Globale Spuren ein-/ausblenden", "Mostrar/ocultar pistas globales",
        "Afficher/Masquer les pistes globales", "Mostra/nascondi tracce globali",
        "Mostrar/Ocultar Pistas Globais", "隐藏/显示全局轨道", "顯示/隱藏通用音軌",
    ]

    /// The Status of a note row. English, Korean and Japanese were read on Logic 13.0.1 (2026-12-30), the others on 13.0
    /// (2026-12-25 and 26). The filter's button is a plural in most of them ("Notes", "Noten").
    private static let eventListNoteRow: [String: String] = [
        "en-US": "Note", "ko-KR": "노트", "ja-JP": "ノート", "de-DE": "Note", "es-ES": "Nota", "fr-FR": "Note",
        "it-IT": "Nota", "pt-BR": "Nota", "zh-CN": "音符", "zh-TW": "音符",
    ]

    static func eventListNoteStatus(locale: String) -> String? { eventListNoteRow[locale] }

    /// Logic.framework Localizable.stringsdict, %ld Event(s)#Dict/Events: `one` and `other` behind the digits.
    private static let eventCountUnits: [String: (one: String, other: String)] = [
        "en-US": (" Event", " Events"), "de-DE": (" Event", " Events"), "es-ES": (" evento", " eventos"),
        "fr-FR": (" évènement", " évènements"), "it-IT": (" evento", " eventi"), "pt-BR": (" evento", " eventos"),
    ]

    /// Whether `unit`, the text behind the digits, counts events. The reader already consumed the digits and any commas.
    static func countsEvents(_ unit: Substring, locale: String, total: Int) -> Bool {
        if let words = eventCountUnits[locale] {
            // The plural rule of French and Brazilian Portuguese counts nought as one.
            let one = total == 1 || (total == 0 && ["fr-FR", "pt-BR"].contains(locale))
            return unit == (one ? words.one : words.other)
        }
        // Korean, Japanese and Chinese: a counter of one or two characters, then the name of the Event tab.
        guard ["ko-KR", "ja-JP", "zh-CN", "zh-TW"].contains(locale),
              let event = AXLocaleValues.eventListTab[locale], unit.hasSuffix(event) else { return false }
        let counter = unit.dropLast(event.count).filter { !$0.isWhitespace }
        return (1...2).contains(counter.count) && counter.allSatisfy { $0.isLetter }
    }

    /// Control-Shift-E as recorded by Logic's Learn under the two-set Korean input source.
    /// This is a diagnostic example, independent of the language of Logic's menus.
    static let koreanTwoSetControlShiftE = "⌃⇧ㄷ"

    /// File, Edit and Track menu-bar titles from Logic.framework's three #mti rows.
    /// The locale detection guard checks every title against the pinned bundle.
    /// Locale detection alone does not qualify a language for a write.
    static let topLevelMenuTitlesByLocale: [(locale: String, titles: Set<String>)] = [
        ("en-US", ["File", "Edit", "Track"]),                       // en.lproj
        ("ko-KR", ["파일", "편집", "트랙"]),                            // ko.lproj
        ("ja-JP", ["ファイル", "編集", "トラック"]),                       // ja.lproj
        ("de-DE", ["Ablage", "Bearbeiten", "Spur"]),                // de.lproj
        ("es-ES", ["Archivo", "Edición", "Pista"]),                 // es.lproj
        ("fr-FR", ["Fichier", "Édition", "Piste"]),                 // fr.lproj
        ("it-IT", ["File", "Modifica", "Traccia"]),                 // it.lproj
        ("pt-BR", ["Arquivo", "Editar", "Pista"]),                  // pt.lproj
        ("zh-CN", ["文件", "编辑", "轨道"]),                            // zh_CN.lproj
        ("zh-TW", ["檔案", "編輯", "音軌"]),                            // zh_TW.lproj
    ]

    /// The Logic release `docs/locale/ui-labels.json` is judged against, declared HERE and nowhere else.
    ///
    /// Every measurement in the ledger names the version and build of the Logic it was read on, taken
    /// from the observation record it cites. A reading whose release differs from this one is not
    /// `measured` on the current Logic, and `Scripts/locale_labels.py` counts it as such per locale.
    /// Moving to a new Logic is therefore one edit: change these two literals, run the census for each
    /// locale (docs/locale/CAMPAIGN-RUNBOOK.md, "When Logic itself is updated"), and the ledger reports exactly what has
    /// not been read on the new release yet. `Scripts/locale_labels.py --check` refuses a second
    /// statement of either value anywhere else in the repository.
    static let currentLogicVersion = "13.0.1"
    static let currentLogicBuild = "7801.111.1"

    enum MatchMode {
        case exact
        case prefix
        case contains
        /// Whole-string equality WITHOUT whitespace trimming, case-insensitive.
        /// Preserves the raw `desc == label` / `desc.lowercased() == label`
        /// semantics used by structural control-bar / track-header locators that
        /// historically compared the AX description verbatim. Distinct from
        /// `.exact`, which trims surrounding whitespace.
        case exactStrict
        /// The label is a title TEMPLATE with one `%@` (Apple's `Undo %@`), and the text matches when
        /// it starts with what precedes the `%@`, ends with what follows it, and has something
        /// non-empty between. The fixed parts compare as `.exact` compares (trimmed, case-insensitive).
        /// Narrow on purpose (#904): only `AXLocalePolicy.editUndoMenuPath` may use it, and
        /// `Scripts/check-template-mode-has-one-user.py` refuses any other user. Not a way to make
        /// a set match more; a label with no `%@` never matches in this mode.
        case template
    }

    /// Logic's strings hold a no-break space where its menus draw a plain one ("Datei …"). They look the
    /// same and name the same item, so no comparison tells them apart: with `.exactStrict` doing so, German
    /// Export was found, refused at the press, and no MIDI export worked.
    static func plain(_ string: String) -> String {
        string.contains("\u{A0}") ? string.replacingOccurrences(of: "\u{A0}", with: " ") : string
    }

    struct LabelSet: Sendable, Equatable {
        let canonical: String
        let variants: [String]
        let rationale: String

        /// The row in Apple's own data these strings are the values of, when there is one.
        ///
        /// A `logic-canon://` reference naming a `(unit, key)`. A `.strings` row is ONE control's
        /// text in every locale at once, so a label that names its row does not need a variant per
        /// language read off a machine running Logic in that language -- which is what ten locales
        /// used to cost, and why six of the ten Logic ships had never been read at all (#892).
        ///
        /// It is not a second copy of the strings. `variants` stays the list this product matches
        /// with, including the tolerance Apple's data deliberately does not contain -- `Auto Punch`
        /// beside `Autopunch`. What the reference adds is a CHECK: for each of the ten locales,
        /// `Scripts/check-labelsets-are-derived.py` requires one of these strings to be the value
        /// Apple ships at that row, by digest, offline, on a machine with no Logic.
        ///
        /// `nil` means no row was named, not that none exists. Measured over all 159 LabelSets:
        /// 112 have a row that one can be chosen from mechanically, 30 are ambiguous between rows
        /// that disagree, and 17 have none -- fourteen of those being lowercase fragments matched
        /// by containment, which were never whole labels and so are not values of anything.
        let derivedFrom: String?

        /// Further rows these strings are ALSO the values of, checked exactly as `derivedFrom` is.
        ///
        /// One control can be named by two rows that agree in most languages and part in a few.
        /// #291: a German Logic 12.3 describes the track header's Mute `Stumm` (read 2026-09-27),
        /// the value of `Localizable.strings` key `Mute`, and the Mixer strip's Mute `Ton aus`
        /// (the de-DE census of 2026-09-12), the value of `Mute#acc`. One `derivedFrom` could
        /// prove only one of them, and a set checked against only the Mixer's row passed while the
        /// header lookup found nothing in German. Each row
        /// named here must be covered in every locale, by the same guard, by digest, offline.
        let alsoDerivedFrom: [String]

        init(canonical: String, variants: [String], rationale: String,
             derivedFrom: String? = nil, alsoDerivedFrom: [String] = []) {
            self.canonical = canonical
            self.variants = variants
            self.rationale = rationale
            self.derivedFrom = derivedFrom
            self.alsoDerivedFrom = alsoDerivedFrom
        }

        var labels: [String] {
            var result: [String] = []
            for label in [canonical] + variants {
                let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, !result.contains(trimmed) {
                    result.append(trimmed)
                }
            }
            return result
        }

        /// Retain the same policy-owned canonical text and matching semantics when a
        /// caller must distinguish that direction from this set's other variants.
        var canonicalOnly: Self {
            Self(canonical: canonical, variants: [], rationale: rationale,
                 derivedFrom: derivedFrom, alsoDerivedFrom: alsoDerivedFrom)
        }

        func matches(_ text: String?, mode: MatchMode = .exact) -> Bool {
            guard let text else { return false }
            let answer = isMatch(text, mode)
            #if DEBUG
            LanguageTrace.decided(canonical, variants, "\(mode)", text, answer)
            #endif
            return answer
        }

        private func isMatch(_ text: String, _ mode: MatchMode) -> Bool {

            // `.exactStrict` compares the verbatim string (no trim) so it
            // preserves the historical `desc == label` semantics exactly. All
            // other modes trim surrounding whitespace, matching the existing
            // migrated policy behavior.
            if mode == .exactStrict {
                guard !text.isEmpty else { return false }
                return labels.contains { AXLocalePolicy.plain(text).caseInsensitiveCompare(AXLocalePolicy.plain($0)) == .orderedSame }
            }

            let candidate = AXLocalePolicy.plain(text).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !candidate.isEmpty else { return false }

            return labels.lazy.map(AXLocalePolicy.plain).contains { label in
                switch mode {
                case .exact:
                    candidate.caseInsensitiveCompare(label) == .orderedSame
                case .prefix:
                    // #60 — diacritic-SENSITIVE, matching `containsAny` (made
                    // sensitive in #122). Folding accents (e.g. "ínspector" →
                    // "inspector") WIDENS matching beyond the stored label and
                    // risks misclassifying accented-Latin AX text in non-EN/KO
                    // locales — the exact locale collision #60 guards against.
                    // The EN/KO LabelSets carry their real diacritics, so
                    // sensitive matching is both safer and correct.
                    candidate.range(
                        of: label,
                        options: [.anchored, .caseInsensitive]
                    ) != nil
                case .contains:
                    // #60 — diacritic-SENSITIVE (same rationale as `.prefix`).
                    candidate.range(
                        of: label,
                        options: [.caseInsensitive]
                    ) != nil
                case .exactStrict:
                    candidate.caseInsensitiveCompare(label) == .orderedSame
                case .template:
                    LabelSet.templateMatches(candidate, template: label)
                }
            }
        }

        /// `.template`: split `template` at its one `%@`; the candidate must start with the part
        /// before it, end with the part after it, and keep a non-blank middle. Diacritic-sensitive
        /// like `.prefix`. The two fixed parts may not overlap in the candidate.
        static func templateMatches(_ candidate: String, template: String) -> Bool {
            let parts = template.components(separatedBy: "%@")
            guard parts.count == 2 else { return false }
            let head = parts[0], tail = parts[1]
            let text = candidate as NSString

            // Find the ranges of head and tail matches
            let headRange: NSRange
            if head.isEmpty {
                headRange = NSRange(location: 0, length: 0)
            } else {
                headRange = text.range(of: head, options: [.anchored, .caseInsensitive])
                if headRange.location == NSNotFound {
                    return false
                }
            }

            let tailRange: NSRange
            if tail.isEmpty {
                tailRange = NSRange(location: text.length, length: 0)
            } else {
                tailRange = text.range(of: tail, options: [.anchored, .backwards, .caseInsensitive])
                if tailRange.location == NSNotFound {
                    return false
                }
            }

            // Check for overlap
            let headEnd = headRange.location + headRange.length
            if headEnd > tailRange.location {
                return false
            }

            // Extract and check middle
            let middle = text.substring(with: NSRange(location: headEnd, length: tailRange.location - headEnd))
            return !middle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        /// True if `haystack` contains ANY label as a substring.
        ///
        /// Faithfully mirrors the inline `combined.contains(token)` control flow
        /// it replaced: Swift's `String.contains` is case-sensitive,
        /// **diacritic-sensitive**, and canonical-equivalence aware. We use
        /// `.caseInsensitive` (inert on the already-lowercased aggregates the
        /// callers pass, and required for the one raw-string site) but
        /// deliberately do NOT add `.diacriticInsensitive` — folding accents
        /// (e.g. "ínspector" → "inspector") would WIDEN matching beyond the
        /// original and risk misclassifying accented-Latin AX text in non-EN/KO
        /// locales. Omitting `.literal` keeps Hangul NFC/NFD canonical matching,
        /// matching `String.contains`.
        /// Normalized-exact membership: trim, collapse internal whitespace runs,
        /// and compare WITHOUT case.
        ///
        /// The three classifier call sites used to normalize inline and then ask
        /// raw `labels.contains(_:)`, which is case-SENSITIVE while the
        /// normalization lowercases. A variant Logic renders with capitals could
        /// therefore never match. Measured live 2026-09-13: German region
        /// readback failed with `Track Content group not found` while the
        /// landmark list printed inside that very error contained
        /// `Spuren enthält` — the label was in the policy and unreachable.
        /// Every other matcher on this type is case-insensitive; this one is now
        /// too, and it owns the normalization so no call site restates it.
        func containsNormalized(_ text: String?) -> Bool {
            guard let text else { return false }
            let normalized = LabelSet.normalize(text)
            guard !normalized.isEmpty else { return false }
            let answer = labels.contains { LabelSet.normalize($0) == normalized }
            #if DEBUG
            LanguageTrace.decided(canonical, variants, "containsNormalized", text, answer)
            #endif
            return answer
        }

        static func normalize(_ text: String) -> String {
            text.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .split { $0.isWhitespace }
                .joined(separator: " ")
        }

        /// Logic answers with the same few hundred help sentences for every slot of every strip.
        /// Comparing each of them again in ten languages took half the time of reading a Mixer
        /// (measured 2026-12-27 with `sample`: 1,872 of 3,852 samples on 37 strips), so the answer
        /// for a sentence is kept. Nothing here depends on Logic's state: same labels, same text, same answer.
        func containsAny(in haystack: String) -> Bool {
            let answer = isAnyIn(haystack)
            #if DEBUG
            LanguageTrace.decided(canonical, variants, "containsAny", haystack, answer)
            #endif
            return answer
        }

        private func isAnyIn(_ haystack: String) -> Bool {
            let question = Question(labels: labels, text: haystack)
            if let known = Self.answers.withLock({ $0[question] }) { return known }
            let answer = labels.contains { haystack.range(of: $0, options: [.caseInsensitive]) != nil }
            Self.answers.withLock {
                if $0.count >= 4096 { $0.removeAll(keepingCapacity: true) }
                $0[question] = answer
            }
            return answer
        }

        private struct Question: Hashable {
            let labels: [String]
            let text: String
        }

        private static let answers = OSAllocatedUnfairLock<[Question: Bool]>(initialState: [:])

        /// True when `haystack` BEGINS with one of the labels.
        ///
        /// Separate from `containsAny` because for some elements the phrase appears inside a
        /// NEIGHBOUR's help as well. Measured in the ko-KR census: the right inspector strip's help
        /// is `오른쪽 인스펙터 채널 스트립. … 왼쪽 인스펙터 채널 스트립의 출력 …`, which contains the
        /// LEFT strip's phrase in a later sentence. A locator built on `containsAny` therefore
        /// accepts the wrong element, and the set that needs this is the one whose name already
        /// said `Prefix`.
        func hasPrefixAny(_ haystack: String) -> Bool {
            let text = haystack.trimmingCharacters(in: .whitespacesAndNewlines)
            let answer = labels.contains { label in
                text.range(of: label, options: [.caseInsensitive, .anchored]) != nil
            }
            #if DEBUG
            LanguageTrace.decided(canonical, variants, "hasPrefixAny", haystack, answer)
            #endif
            return answer
        }
    }

    struct MenuPath: Sendable, Equatable {
        let bar: LabelSet
        let item: LabelSet
        let itemMode: MatchMode

        init(bar: LabelSet, item: LabelSet, itemMode: MatchMode = .exact) {
            self.bar = bar
            self.item = item
            self.itemMode = itemMode
        }
    }

    static let viewMenuBar = LabelSet(
        canonical: "View",
        variants: ["보기", "表示", "Ansicht", "Visualización", "Présentation", "Vista", "Visualizar", "显示", "顯示方式"],
        rationale: "Top-level menu titles expose no stable AXIdentifier in Logic. German read 2026-09-12 by aligning the en-US and de-DE navigation-free censuses of that day (#876): 1986 aligned pairs with 13 base and 2 target rows unplaced, and this label's string was read off a de-DE element whose AX role its own name requires. Extended on 2026-09-16 from the row Apple keys this menu title under -- Apple suffixes menu titles `#mti` and all 48 such keys carry all ten locales -- so every language Logic ships is covered. The reference and its value are cited in docs/observations/2026-09-16-seven-languages-reported-unknown.json. The variants read off running Logics before this change are each one of that row's own values -- nothing measured was dropped, and nothing was typed.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/View%23mti#value"
    )

    /// The third item this Logic build spells without a Show/Hide verb: the
    /// View menu's entry is `Mixer`, not `Show Mixer`, in all three censuses of
    /// 2026-09-05. Found by a unit-test fixture failing on its NEIGHBOUR — the
    /// near-miss check did not report it, because `Show Mixer` against `Mixer`
    /// scores 0.72 and the cutoff is 0.86, which is the limit that check prints
    /// beside its own output.
    /// The View menu's mixer entry CARRIES ITS VERB and changes with the pane's state. Measured
    /// 2026-09-06 by opening the menu before reading it:
    ///
    ///     mixer closed -> `Show Mixer`      mixer open -> `Hide Mixer`
    ///
    /// It never reads bare `Mixer`. A run of #778 changed the canonical to `Mixer` on the strength
    /// of the en-US census, which records `AXMenuItem[Mixer]` under the View menu — and that value
    /// is STALE: the census walks the menu bar without opening the menus, so a state-dependent item
    /// is recorded with whatever name was cached when the menu was last built. Reading the same
    /// item without opening it reproduces `Mixer` today while the opened menu says `Show Mixer`.
    ///
    /// The consequence was not cosmetic: the reveal looks the item up by exact match, so with the
    /// mixer closed it found nothing — `mixer_reveal_menu_item_found: false` — and
    /// `plugins.get_inventory` returned State B `mixer_not_visible` on a Logic whose View menu had
    /// the entry all along.
    ///
    /// Both English forms are listed because the reveal must FIND the item in either state; which
    /// one is present is what tells it whether a click is needed. The Korean form is the one this
    /// label shipped with before that change. Additional discovery values below are the shipped
    /// dynamic Show/Hide action rows, not a claim that a stale census qualified their direction.
    static let showMixerMenuItem = LabelSet(
        canonical: "Show Mixer",
        variants: ["Hide Mixer", "믹서 보기", "믹서 가리기", "Mixer einblenden", "Mixer ausblenden",
                   "Mostrar mezclador", "Ocultar mezclador", "Afficher la table de mixage", "Masquer la table de mixage",
                   "Mostra mixer", "Nascondi mixer", "ミキサーを表示", "ミキサーを非表示", "Mostrar Mixer", "Ocultar Mixer",
                   "显示混音器", "隐藏混音器", "顯示混音器", "隱藏混音器"],
        rationale: "Discovers the dynamic Mixer action before structural readback. The MAMobileGeneralUI Show/Hide Mixer keys describe exactly the two actions read on the opened EN/KO desktop menu; bare Mixer and preferences rows do not. Shipped additional discovery values do not establish native ten-locale navigation or restoration.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMobileGeneralUI.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Show%20Mixer#value",
        alsoDerivedFrom: ["logic-canon://strings/Contents%2FFrameworks%2FMAMobileGeneralUI.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Hide%20Mixer#value"]
    )

    /// Discovery and direction are distinct: a known opposite action never authorizes the leaf.
    static let mixerMenuShowDirection = LabelSet(
        canonical: "Show Mixer",
        variants: ["믹서 보기", "Mixer einblenden", "Mostrar mezclador", "Afficher la table de mixage",
                   "Mostra mixer", "ミキサーを表示", "Mostrar Mixer", "显示混音器", "顯示混音器"],
        rationale: "Own dynamic Show Mixer action direction, from the same action row as discovery. Native locale/navigation scope is unchanged.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMobileGeneralUI.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Show%20Mixer#value"
    )
    static let mixerMenuHideDirection = LabelSet(
        canonical: "Hide Mixer",
        variants: ["믹서 가리기", "Mixer ausblenden", "Ocultar mezclador", "Masquer la table de mixage",
                   "Nascondi mixer", "ミキサーを非表示", "Ocultar Mixer", "隐藏混音器", "隱藏混音器"],
        rationale: "Own dynamic Hide Mixer action direction, from the same action row as discovery. Native locale/navigation scope is unchanged.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMobileGeneralUI.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Hide%20Mixer#value"
    )

    static let windowMenuBar = LabelSet(
        canonical: "Window",
        variants: ["윈도우", "ウインドウ", "Fenster", "Ventana", "Fenêtre", "Finestra", "Janela", "窗口", "視窗"],
        rationale: "Top-level menu titles expose no stable AXIdentifier in Logic. German read 2026-09-12 by aligning the en-US and de-DE navigation-free censuses of that day (#876): 1986 aligned pairs with 13 base and 2 target rows unplaced, and this label's string was read off a de-DE element whose AX role its own name requires. Extended on 2026-09-16 from the row Apple keys this menu title under -- Apple suffixes menu titles `#mti` and all 48 such keys carry all ten locales -- so every language Logic ships is covered. The reference and its value are cited in docs/observations/2026-09-16-seven-languages-reported-unknown.json. The variants read off running Logics before this change are each one of that row's own values -- nothing measured was dropped, and nothing was typed.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Window%23mti#value"
    )

    /// This Logic build shows `All Plug-in Windows`, with no verb. `Hide All
    /// Plug-in Windows` stood here and matches nothing; the item is a leaf with
    /// no submenu, so the old spelling could not resolve at a deeper level
    /// either. All three forms below are verbatim from the censuses of
    /// 2026-09-05 — the Korean one carried `…가리기`, "…hide", and was wrong for
    /// the same reason the English one was.
    static let hideAllPluginWindowsMenuItem = LabelSet(
        canonical: "All Plug-in Windows",
        variants: ["모든 플러그인 윈도우", "すべてのプラグインウインドウ", "Alle Plug-in-Fenster", "Todas las ventanas de módulos", "Toutes les fenêtres de module", "tutte le finestre dei plugin", "Todas as Janelas de Plug‑ins", "所有插件窗口", "所有外掛模組視窗"],
        rationale: "Best-effort cleanup so stale plugin windows do not steal later menu focus. German read 2026-09-12 by aligning the en-US and de-DE navigation-free censuses of that day (#876): 1986 aligned pairs with 13 base and 2 target rows unplaced, and this label's string was read off a de-DE element whose AX role its own name requires."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control, keyed `#acc` in Apple's own namespace; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/All%20Plug-in%20Windows%23acc#value"
    )

    /// Same change, and this one was load-bearing: `edit.toggle_step_input`
    /// resolves this item, and with `Show Step Input Keyboard` it answered
    /// State C `element_not_found` and opened nothing — on an ENGLISH Logic,
    /// twice, with the window list unchanged across both calls. Logic shows
    /// `Step Input Keyboard`.
    /// Logic prefixes this item with a VERB that its own label set does not carry. Measured live on
    /// 2026-09-12, Logic 12.3 (6674), en-US UI: the Window menu offers `Show Step Input Keyboard`,
    /// and — unlike most show/hide pairs — it reads `Show …` in BOTH states. Clicking it with the
    /// window already open still closes it, so the verb is not a state readback either.
    ///
    /// An `.exact` match on the bare name therefore matched nothing, and `edit.toggle_step_input`
    /// answered `Window > Step Input Keyboard was not found` on a menu that plainly carries it. The
    /// path below matches on CONTAINMENT of the measured core string, so the verb may be present or
    /// absent and may be localized independently of the name — which is what the Korean and
    /// Japanese forms here already assume, since neither was measured WITH a verb attached.
    static let showStepInputKeyboardMenuItem = LabelSet(
        canonical: "Step Input Keyboard",
        variants: ["스텝 입력 키보드", "ステップインプットキーボード", "Step-Input-Keyboard", "Teclado de introducción por pasos", "Clavier d’entrée pas à pas", "tastiera di inserimento step", "Teclado de Entrada de Passos", "逐个输入键盘", "循步輸入鍵盤"],
        rationale: "Native Window-menu toggle, matched by containment because Logic prefixes a verb this set does not carry. German read 2026-09-12 by aligning the en-US and de-DE navigation-free censuses of that day (#876): 1986 aligned pairs with 13 base and 2 target rows unplaced, and this label's string was read off a de-DE element whose AX role its own name requires."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control, keyed `#acc` in Apple's own namespace; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Step%20Input%20Keyboard%23acc#value"
    )

    /// Japanese measured live 2026-09-06, from Logic's own window list during a toggle:
    /// `lpm-locale-campaign - ステップインプットキーボード`. No navigation-free census can carry
    /// this string — the window does not exist until the operation opens it — which is why the
    /// gap survived three censuses and two rounds of menu-label work.
    ///
    /// Its absence is the SECOND half of why `edit.toggle_step_input` was dead in Japanese. With
    /// the menu labels fixed the AX channel found the item and pressed it, the window opened, and
    /// then this readback could not see it: twenty polls, State C, and the chain fell through to
    /// the key-command destination, which toggles the window but cannot read anything back. The
    /// operation reported State B `readback_unavailable` about a window that was plainly open.
    static let stepInputKeyboardWindowTitle = LabelSet(
        canonical: "Step Input Keyboard",
        variants: ["스텝 입력 키보드", "ステップインプットキーボード", "Step-Input-Keyboard", "Teclado de introducción por pasos", "Clavier d’entrée pas à pas", "tastiera di inserimento step", "Teclado de Entrada de Passos", "逐个输入键盘", "循步輸入鍵盤"],
        rationale: "Verifies the Step Input Keyboard window opened or closed after the menu action."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control, keyed `#acc` in Apple's own namespace; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Step%20Input%20Keyboard%23acc#value"
    )

    /// Variants are READ FROM THE LIVE MENU BAR, never translated by hand. Measured on a Korean
    /// Logic 12.3: the File menu is `파일` and its first entry is `신규` (U+C2E0 U+ADDC) — not the
    /// `새로 만들기` a translator would reach for, which is the whole reason these are measured.
    /// Event List column headers. Every variant is READ FROM A LIVE LOGIC, never translated.
    /// Measured 2026-08-11 on Logic 12.3 in Korean; the English forms stay the canonical column
    /// identity, so a snapshot taken in one language is comparable with one taken in another.
    ///
    /// The collector compared these positionally against English literals, so on a Korean Logic it
    /// threw `headerMismatch` and the note readback could not run at all — the `English and Korean
    /// locale coverage` proof `MIDIProviderGate` requires of this provider.
    static let eventListColumnL = LabelSet(canonical: "L", variants: ["G", "S", "E", "锁定", "左"],
        rationale: "Event List lock column; unlabelled in every locale measured."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/L#value")
    static let eventListColumnM = LabelSet(canonical: "M", variants: ["静音"],
        rationale: "Event List mute column."
            + " The Event List builds its columns in code -- no nib in the bundle names `EventListView` -- and `-[EventListView columnTitle:forMenu:]` looks each header up in Logic.framework's own Localizable.strings under this key. Read from the shipped binary on 2026-09-20 (Logic 12.3 build 6674) rather than chosen because a value matched: docs/observations/2026-09-20-the-event-list-names-its-columns-in-code.json. Checked offline per locale by Scripts/check-labelsets-are-derived.py."
            + " Nine locales spell it `M`; Simplified Chinese spells it 静音 -- mute -- which is"
            + " also what separates this row from MAMixer's `M`, whose zh_CN value stays `M`.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/M#value")
    static let eventListColumnPosition = LabelSet(canonical: "Position", variants: ["위치", "ポジション", "Posición", "Posizione", "Posição", "位置"],
        rationale: "Event List position column."
            + " The Event List builds its columns in code -- no nib in the bundle names `EventListView` -- and `-[EventListView columnTitle:forMenu:]` looks each header up in Logic.framework's own Localizable.strings under this key. Read from the shipped binary on 2026-09-20 (Logic 12.3 build 6674) rather than chosen because a value matched: docs/observations/2026-09-20-the-event-list-names-its-columns-in-code.json. Checked offline per locale by Scripts/check-labelsets-are-derived.py."
            + " Japanese reads ポジション here. Seven rows in the bundle carry `Position` in English"
            + " and three of them read 位置 in Japanese; which one this column uses could not be"
            + " decided by value alone, which is why the binary was read.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Position#value")
    static let eventListColumnStatus = LabelSet(canonical: "Status", variants: ["상태", "状況", "Estado", "État", "Stato", "状态", "狀態"],
        rationale: "Event List status column; identity is the canonical English form."
            + " Logic 13 removed the old ContentRelocation nib row; the surviving Logic.framework Status row carries exactly these ten locale values. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Status#value")
    static let eventListColumnChannel = LabelSet(canonical: "Ch", variants: ["채널", "Kan.", "Can.", "Ca.", "Canale", "Canal", "通道", "聲道"],
        rationale: "Event List channel column; identity is the canonical English form."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Ch#value")
    static let eventListColumnNumber = LabelSet(canonical: "Num", variants: ["번호", "番号", "Núm.", "Nombre", "Núm", "编号", "數量"],
        rationale: "Event List number column; identity is the canonical English form."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Num#value")
    static let eventListColumnValue = LabelSet(canonical: "Val", variants: ["값", "値", "Val.", "Valeur", "值"],
        rationale: "Event List value column; identity is the canonical English form."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Val#value")
    static let eventListColumnLengthInfo = LabelSet(canonical: "Length/Info", variants: ["길이/정보", "長さ/情報", "Länge/Info", "Longitud/info", "Durée/Infos", "Lunghezza/informazioni", "Duração/Informações", "长度/简介", "長度/資訊"],
        rationale: "Event List length column; identity is the canonical English form."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Length%2FInfo#value")

    /// Event-type filter titles derived from the cited rows in Apple's Localizable.strings. The
    /// Event pane also carries three non-filter checkboxes, so the collector still binds each
    /// filter by its audited title instead of treating every checkbox in the pane as filter
    /// evidence. The 2026-09-13 Event List record includes matching Korean spellings but also an
    /// English-only limit, so it is not credited here as a Korean live measurement.
    static let eventListFilterNotes = LabelSet(
        canonical: "Notes", variants: ["노트", "ノート", "Noten", "Notas", "Note", "音符"],
        rationale: "Event List note-event filter; ten-locale titles derived from the cited Apple row.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Notes#value"
    )
    static let eventListFilterProgramChange = LabelSet(
        canonical: "Progr. Change", variants: ["프로그램 체인지", "Cambio de progr.", "Changement de progr.", "Modifica di programma", "Mudança de Prog.", "音色变化", "程式更動"],
        rationale: "Event List program-change filter; ten-locale titles derived from the cited Apple row.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Progr.%20Change#value"
    )
    static let eventListFilterPitchBend = LabelSet(
        canonical: "Pitch Bend", variants: ["피치 벤드", "ピッチベンド", "Pitchbend", "Inflexión de tono", "弯音", "滑音", "彎音", "Pitch bend"],
        rationale: "Event List pitch-bend filter; ten-locale titles derived from the cited Apple row. Logic 12.3 (6674) shipped 滑音 in zh_TW; Logic 13.0 (7801) ships 彎音, and 滑音 stays for 12.x.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Pitch%20Bend#value"
    )
    static let eventListFilterController = LabelSet(
        canonical: "Controller", variants: ["컨트롤러", "コントローラ", "Controlador", "Contrôleur", "控制器"],
        rationale: "Event List controller filter; ten-locale titles derived from the cited Apple row.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Controller#value"
    )
    static let eventListFilterAftertouch = LabelSet(
        canonical: "Aftertouch", variants: ["애프터터치", "アフタータッチ", "触后", "後觸"],
        rationale: "Event List aftertouch filter; ten-locale titles derived from the cited Apple row.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Aftertouch#value"
    )
    static let eventListFilterPolyAftertouch = LabelSet(
        canonical: "Poly Aftertouch", variants: ["폴리포닉 애프터터치", "ポリアフタータッチ", "Aftertouch polifónico", "Aftertouch poly.", "Aftertouch polifonico", "Aftertouch Polif.", "复音触后", "多重後觸"],
        rationale: "Event List polyphonic-aftertouch filter; ten-locale titles derived from the cited Apple row.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Poly%20Aftertouch#value"
    )
    static let eventListFilterSystemExclusive = LabelSet(
        canonical: "Syst. Exclusive", variants: ["시스템 고유", "SysEx", "Exclusivo sist.", "Esclusivo del sistema", "系统专用", "系統保留"],
        rationale: "Event List system-exclusive filter; ten-locale titles derived from the cited Apple row.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Syst.%20Exclusive#value"
    )
    static let eventListFilterAdditionalInfo = LabelSet(
        canonical: "Additional Info", variants: ["추가 정보", "追加情報", "Weitere Infos", "Inform. adicional", "Infos complémentaires", "Informazioni aggiuntive", "Informações Adicionais", "附加信息", "附加資訊"],
        rationale: "Event List additional-info filter; ten-locale titles derived from the cited Apple row.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Additional%20Info#value"
    )

    /// The region-level header, which is how the collector tells "you are looking at the wrong level"
    /// apart from "Logic changed its columns". Measured in Korean as
    /// `["L","M","위치","이름","트랙","길이"]`.
    static let eventListColumnName = LabelSet(canonical: "Name", variants: ["이름", "名前", "Nombre", "Nom", "Nome", "名称", "名稱"],
        rationale: "Region-level name column; distinguishes the region list from the event list."
            + " The Event List builds its columns in code -- no nib in the bundle names `EventListView` -- and `-[EventListView columnTitle:forMenu:]` looks each header up in Logic.framework's own Localizable.strings under this key. Read from the shipped binary on 2026-09-20 (Logic 12.3 build 6674) rather than chosen because a value matched: docs/observations/2026-09-20-the-event-list-names-its-columns-in-code.json. Checked offline per locale by Scripts/check-labelsets-are-derived.py."
            + " Eighteen rows in the bundle carry `Name` in English, seventeen of them with the"
            + " same ten-locale spelling, so the values were never in doubt and the row was.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Name#value")
    /// Mixer name-field label, not the strip's own description or the field's value.
    /// The Korean census reads AXTextField description `이름`, value `Audio 1`, and name-field
    /// help (2026-09-05-ko-KR-navigation-free.census.json). The values of Apple's Name row
    /// supply the localized label spellings; identity is still the separately read AXValue.
    static let mixerStripNameField = LabelSet(
        canonical: "Name", variants: ["이름", "名前", "Nombre", "Nom", "Nome", "名称", "名稱", "Name"],
        rationale: "Semantic channel-strip Name text field; excludes fader readouts and opaque strip metadata.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Name#value")
    static let eventListColumnTrack = LabelSet(canonical: "Trk", variants: ["트랙", "Pista", "Piste", "Trc", "Pis", "轨道", "音軌"],
        rationale: "Region-level track column; distinguishes the region list from the event list."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Trk#value")
    static let eventListColumnLength = LabelSet(canonical: "Length", variants: ["길이", "長さ", "Länge", "duración", "Durée", "Lunghezza", "Duração", "长度", "長度"],
        rationale: "Region-level length column; distinguishes the region list from the event list."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control, keyed `#und` in Apple's own namespace; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Length%23und#value")

    /// The Event pane's "position and length as Time" toggle. Matched by title on the pane's own View
    /// menu; a Time-mode reading is refused because the collector's tick arithmetic assumes bars and
    /// beats. Korean variant to be measured before it is claimed — this entry has not been read on a
    /// non-English Logic yet, and an invented translation is worse than an English-only match that
    /// fails closed.
    static let eventPositionAsTimeMenuItem = LabelSet(
        canonical: "Event Position and Length as Time",
        variants: ["이벤트 위치 및 길이를 시간으로", "イベントの位置と長さを時間で表示", "Event-Position und Länge als Zeit einblenden", "Posición y longitud del evento como tiempo", "Position et durée de l’évènement sous forme de temps", "Posizione e durata evento come tempo", "Posição e Duração do Evento como Tempo", "用时间表示的事件位置和长度", "以時間顯示事件位置和長度"],
        rationale: "Decides whether Event List positions are bar/beat or timecode; read-only."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Event%20Position%20and%20Length%20as%20Time#value"
    )

    static let projectSettingsMenuItem = LabelSet(
        canonical: "Project Settings",
        variants: ["프로젝트 설정", "プロジェクト設定", "Projekteinstellungen", "Ajustes del proyecto", "Réglages du projet", "Impostazioni progetto", "Ajustes do projeto", "项目设置", "計畫案設定"],
        rationale: "Project Settings > Smart Tempo (#304), from Logic’s menu and settings resources.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Project%20Settings#value"
    )

    /// The title of the settings window after the project's name. French shortens it: the menu says
    /// "Réglages du projet", the window "Réglages Projet".
    static let projectSettingsWindowTitle = LabelSet(
        canonical: "Project Settings",
        variants: ["프로젝트 설정", "プロジェクト設定", "Projekteinstellungen", "Ajustes del proyecto", "Réglages Projet", "Impostazioni progetto", "Ajustes do projeto", "项目设置", "計畫案設定"],
        rationale: "The window of File > Project Settings (#304). Its title is a row of its own beside the menu item's; read 2027-01-01 on a French Logic 13.0.1 as `Recipes.logicx - Réglages Projet`.",
        derivedFrom: "logic-canon://nibstrings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FSongSettings.strings/en/605.title#value"
    )

    static let smartTempoSettingsMenuItem = LabelSet(
        canonical: "Smart Tempo…",
        variants: ["스마트 템포…", "スマートテンポ…", "Smart Tempo …", "Tempo inteligente…", "Ritmo smart…", "Andamento Inteligente…", "智能速度…", "智慧拍速⋯", "Smart Tempo", "스마트 템포", "スマートテンポ", "Tempo inteligente", "Ritmo smart", "Andamento Inteligente", "智能速度", "智慧拍速"],
        rationale: "Project Settings > Smart Tempo (#304), from Logic’s menu and settings resources.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Smart%20Tempo%E2%80%A6#value",
        alsoDerivedFrom: ["logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Smart%20Tempo#value"]
    )

    static let projectTempoModeLabel = LabelSet(
        canonical: "Project Tempo Mode:",
        variants: ["프로젝트 템포 모드:", "“プロジェクトテンポ”モード:", "Projekttempomodus:", "Modo de tempo del proyecto:", "Mode Tempo du projet :", "Modalità ritmo progetto:", "Modo de andamento do projeto:", "项目速度模式：", "計畫案拍速模式："],
        rationale: "Project Settings > Smart Tempo (#304), from Logic’s menu and settings resources.",
        derivedFrom: "logic-canon://nibstrings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FSongSettingsSmartTempo.strings/en/100213.title#value"
    )

    static let regionGeneral = LabelSet(
        canonical: "General",
        variants: ["Allgemein", "Général", "Generali", "一般", "일반", "Geral", "通用"],
        rationale: "Region inspector General section and Smart Tempo choices (#304).",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/General#value"
    )

    static let regionMore = LabelSet(
        canonical: "More",
        variants: ["Mehr", "Más", "Plus", "Altro", "その他", "더 보기", "Mais", "更多"],
        rationale: "Region inspector General section and Smart Tempo choices (#304).",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/More#value"
    )

    static let regionFlex = LabelSet(
        canonical: "Flex",
        variants: [],
        rationale: "Region inspector General section and Smart Tempo choices (#304).",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Flex#value"
    )

    static let regionSmartTempo = LabelSet(
        canonical: "Smart Tempo",
        variants: ["Tempo inteligente", "Ritmo smart", "スマートテンポ", "스마트 템포", "Andamento Inteligente", "智能速度", "智慧拍速"],
        rationale: "Region inspector General section and Smart Tempo choices (#304).",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Smart%20Tempo#value"
    )

    static let regionExpanded = LabelSet(
        canonical: "Expanded",
        variants: ["Erweitert", "Expandido", "Développé", "Espansa", "展開済み", "확장됨", "Expandida", "已展开", "已展開"],
        rationale: "Region inspector General section and Smart Tempo choices (#304).",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAApplication.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Expanded#value"
    )

    static let regionCollapsed = LabelSet(
        canonical: "Collapsed",
        variants: ["Reduziert", "Contraído", "Condensé", "Contratto", "非表示", "축소됨", "Contraída", "已收起", "已收合"],
        rationale: "Region inspector General section and Smart Tempo choices (#304).",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAApplication.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Collapsed#value"
    )

    static let deleteManualFlexMarkers = LabelSet(
        canonical: "Delete Manual Flex Markers?\nChoosing “Off” as the Smart Tempo mode requires existing manual flex markers to be deleted. Proceed?",
        variants: ["Manuelle Flex-Marker löschen?\nFür den Smart Tempo-Modus „Aus“ müssen vorhandene manuelle Flex-Marker gelöscht werden. Fortfahren?",
                   "¿Eliminar los marcadores Flex manuales?\nSe ha seleccionado Desactivado, porque el modo de tempo inteligente requiere que se eliminen los marcadores Flex manuales existentes. ¿Quieres continuar?",
                   "Supprimer les marqueurs Flex manuels ?\nPour désactiver le mode « Smart Tempo », vous devez supprimer des marqueurs Flex manuels existants. Voulez-vous continuer ?",
                   "Vuoi eliminare i marcatori Flex manuali?\nPer scegliere No come modalità di “Ritmo smart”, è necessario eliminare i marcatori Flex manuali esistenti. Vuoi procedere?",
                   "手動のFlexマーカーを削除しますか?\nスマートテンポモードを“オフ”にすると、既存の手動のFlexマーカーが削除されます。続行しますか?",
                   "수동 Flex 마커를 삭제하겠습니까?\n스마트 템포 모드를 ‘끔’으로 선택하려면 기존 수동 Flex 마커를 삭제해야 합니다. 계속하겠습니까?",
                   "Apagar marcadores flex manuais?\nSe você desativar o modo de andamento inteligente, todos os marcadores flex manuais serão apagados. Deseja prosseguir?",
                   "要删除手动 Flex 标记吗？\n将智能速度模式选为“关”需要删除现有手动 Flex 标记。要继续吗？",
                   "要刪除手動 Flex 標記嗎？\n選擇「關閉」作為「智慧拍速」模式，需要刪除現有的手動 Flex 標記。要繼續嗎？"],
        rationale: "Both lines of the Smart Tempo Off confirmation (LB-241).",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Delete%20Manual%20Flex%20Markers%3F%0AChoosing%20%E2%80%9COff%E2%80%9D%20as%20the%20Smart%20Tempo%20mode%20requires%20existing%20manual%20flex%20markers%20to%20be%20deleted.%20Proceed%3F#value"
    )

    static let regionTempoOff = LabelSet(
        canonical: "Off",
        variants: ["Off (Ignore File Tempo)", "Aus (Tempo der Datei ignorieren)",
                   "Desactivado (ignorar tempo del archivo)", "Désactivé (ignorer le tempo du fichier)",
                   "No (ignora ritmo del file)", "オフ（ファイルテンポを無視）", "끔(파일 템포 무시)",
                   "Desativado (Ignorar Andamento do Arquivo)", "关（忽略文件速度）", "關閉（忽略檔案拍速）",
                   "Aus", "Desactivado", "Désactivé", "Non attivo", "オフ", "끔", "Desativado", "关", "關閉"],
        rationale: "Region inspector General section and Smart Tempo choices (#304).",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Off#value",
        alsoDerivedFrom: ["logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Off%20%28Ignore%20File%20Tempo%29#value"]
    )

    static let regionTempoOn = LabelSet(
        canonical: "On",
        variants: ["Ein", "Sí", "Activé", "Attivo", "オン", "켬", "Ativado", "开", "開啟"],
        rationale: "Region inspector General section and Smart Tempo choices (#304).",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/On#value"
    )

    static let regionAlignBars = LabelSet(
        canonical: "On + Align Bars",
        variants: ["Ein + Takte ausrichten", "Activado + Alinear compases", "Activé + Aligner les mesures", "Attivo + Allinea misure", "オン＋小節を揃える", "켬 + 마디 정렬", "Ativado + Alinhar Compassos", "开 + 匹配小节", "開啟 + 對齊小節"],
        rationale: "Region inspector General section and Smart Tempo choices (#304).",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/On%20%2B%20Align%20Bars#value"
    )

    static let regionAlignBeats = LabelSet(
        canonical: "On + Align Bars and Beats",
        variants: ["Ein + Takte und Beats ausrichten", "Activado + Alinear compases y tiempos", "Activé + Aligner les mesures et les temps", "Attivo + Allinea misure e battiti", "オン＋小節とビートを揃える", "켬 + 마디 및 비트 정렬", "Ativado + Alinhar Compassos e Batidas", "开 + 匹配小节和节拍", "開啟 + 對齊小節和節拍"],
        rationale: "Region inspector General section and Smart Tempo choices (#304).",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/On%20%2B%20Align%20Bars%20and%20Beats#value"
    )

    static let regionTempoEntries = [regionTempoOff, regionTempoOn, regionAlignBars, regionAlignBeats]

    static let keepProjectTempo = LabelSet(
        canonical: "Keep Project Tempo",
        variants: ["프로젝트 템포 유지", "プロジェクトテンポを保持", "Projekttempo beibehalten", "Conservar tempo del proyecto", "Garder le tempo du projet", "Mantieni il ritmo del progetto", "Manter Andamento do Projeto", "保留项目速度", "保留計畫案拍速"],
        rationale: "Project Settings > Smart Tempo (#304), from Logic’s menu and settings resources.",
        derivedFrom: "logic-canon://nibstrings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FSongSettingsSmartTempo.strings/en/100219.title#value"
    )

    static let adaptProjectTempo = LabelSet(
        canonical: "Adapt Project Tempo",
        variants: ["프로젝트 템포 조정", "プロジェクトテンポを調整", "Projekttempo anpassen", "Adaptar tempo del proyecto", "Adapter le tempo du projet", "Adatta il ritmo del progetto", "Adaptar Andamento do Projeto", "调整项目速度", "調整計畫案拍速"],
        rationale: "Project Settings > Smart Tempo (#304), from Logic’s menu and settings resources.",
        derivedFrom: "logic-canon://nibstrings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FSongSettingsSmartTempo.strings/en/100233.title#value"
    )

    static let automaticProjectTempo = LabelSet(
        canonical: "Automatic",
        variants: ["자동", "自動", "Automatisch", "Automático", "Automatique", "Automatico", "自动"],
        rationale: "Project Settings > Smart Tempo (#304), from Logic’s menu and settings resources.",
        derivedFrom: "logic-canon://nibstrings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FSongSettingsSmartTempo.strings/en/100234.title#value"
    )

    static let fileMenuBar = LabelSet(
        canonical: "File",
        variants: ["파일", "ファイル", "Ablage", "Archivo", "Fichier", "Arquivo", "文件", "檔案"],
        rationale: "Top-level menu titles expose no stable AXIdentifier in Logic. German read 2026-09-12 by aligning the en-US and de-DE navigation-free censuses of that day (#876): 1986 aligned pairs with 13 base and 2 target rows unplaced, and this label's string was read off a de-DE element whose AX role its own name requires. Extended on 2026-09-16 from the row Apple keys this menu title under -- Apple suffixes menu titles `#mti` and all 48 such keys carry all ten locales -- so every language Logic ships is covered. The reference and its value are cited in docs/observations/2026-09-16-seven-languages-reported-unknown.json. The variants read off running Logics before this change are each one of that row's own values -- nothing measured was dropped, and nothing was typed.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/File%23mti#value"
    )

    /// #885 -- the three strings `project.new`'s chooser branch matched as bare English literals, so
    /// that branch could never match on a non-English Logic. Korean read live 2026-09-15 on Logic
    /// 12.3 (6674) via `파일 > 템플릿으로부터 신규…` with no document open; record
    /// `2026-09-15-the-korean-project-chooser-names-itself`. ja-JP and de-DE are NOT measured and
    /// carry no variant, so this reader gains nothing on those hosts until someone reads them --
    /// which is the point: a translated guess would look right and match nothing.
    static let projectChooserWindowTitle = LabelSet(
        canonical: "Choose a Project",
        variants: ["프로젝트 선택", "プロジェクトを選択", "Wähle ein Projekt aus", "Seleccionar un proyecto", "Choisir un projet", "Scegli un progetto", "Escolha um projeto", "选取项目", "選擇計畫案"],
        rationale: "Identifies Logic's New Project chooser by its AXWindow title; read-only classification. Korean read live 2026-09-15 off the window `파일 > 템플릿으로부터 신규…` opened with no document, whose title was `프로젝트 선택` exactly (AXStandardWindow, not an AXDialog). ja-JP and de-DE were unmeasured as of that date (#885) -- superseded below."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Choose%20a%20Project#value"
    )

    static let projectChooserCommitButton = LabelSet(
        canonical: "Choose",
        variants: ["선택", "選択", "Auswählen", "Seleccionar", "Choisir", "Scegli", "Escolher", "选取", "選擇"],
        rationale: "The chooser's commit control, matched by AXButton title. Korean read live 2026-09-15 beside `취소` and `기존 프로젝트 열기…` in the same census (#885). ja-JP and de-DE were unmeasured as of that date -- superseded below."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Choose#value"
    )

    static let projectChooserEmptyProjectLabel = LabelSet(
        canonical: "Empty Project",
        variants: ["비어 있는 프로젝트", "空のプロジェクト", "Leeres Projekt", "Proyecto vacío", "Projet vide", "Progetto vuoto", "Projeto Vazio", "空项目", "空白計畫案"],
        rationale: "The Empty Project tile's label, read as an AXStaticText value after selecting the `새로운 프로젝트` category. Korean read live 2026-09-15 (#885); the details panel alongside it read `비어 있는 프로젝트 생성`, which is how the selection is confirmed without a coordinate. ja-JP and de-DE were unmeasured as of that date -- superseded below."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Empty%20Project#value"
    )

    static let newProjectMenuItem = LabelSet(
        canonical: "New",
        variants: ["신규", "新規", "Neu", "Nuevo", "Nouveau", "Nuovo", "Novo", "新建", "新增", "Nueva"],
        rationale: "The Spanish File menu title comes from the arrange menu census. Reveals the New Project chooser, or creates the project directly where Logic skips it. German read 2026-09-12 by aligning the en-US and de-DE navigation-free censuses of that day (#876): 1986 aligned pairs with 13 base and 2 target rows unplaced, and this label's string was read off a de-DE element whose AX role its own name requires."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control, keyed `#mti` in Apple's own namespace; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/New%23mti#value"
    )

    /// #369: File > Export. Both forms were read from Logic's File menu; no other locale has been
    /// measured for this submenu, so callers must refuse rather than translate or guess one.
    /// The application menu-bar item. The product NAME is not translated, but its SPACE is, and NOT
    /// along the lines anyone would guess: en-US and ja-JP spell it `Logic Pro` with U+0020, while
    /// ko-KR and de-DE spell it `Logic\u{00A0}Pro` with a NON-BREAKING space. A literal
    /// `"Logic Pro"` therefore matches nothing on a Korean or German Logic, and a menu walk that
    /// starts there silently finds no Control Surfaces submenu — a wall that reads as a missing
    /// feature rather than as a missing character. Measured on all four navigation-free censuses;
    /// the first draft of this comment asserted Korean used U+0020 and the census said otherwise.
    static let applicationMenuBarItem = LabelSet(
        canonical: "Logic Pro",
        variants: ["Logic\u{00A0}Pro"],
        rationale: "MEASURED on all four navigation-free censuses, reading the AXMenuBarItem title: en-US 2026-09-12 and ja-JP 2026-09-05 read `Logic Pro` (U+0020); ko-KR 2026-09-05 and de-DE 2026-09-12 read `Logic\u{00A0}Pro` (U+00A0). Menu-bar items publish no AXIdentifier, so the title is the only handle."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Logic%20Pro#value"
    )

    // MARK: - Control Surface Setup (#884 / #862)
    //
    // Logic ships with NO control surface installed, and until one is, every MCU send this server
    // makes is discarded silently: `logic_system health` still reports `mcu.connected: true`
    // because that flag is set by ANY inbound traffic rather than by a handshake reply. Installing
    // the device is a GUI-only route, so these labels exist to drive it without English literals.
    //
    // The menu-path labels below are measured on BOTH en-US and ko-KR, from the navigation-free
    // censuses of 2026-09-12 and 2026-09-05 respectively. The Setup WINDOW's own labels are read
    // live on ko-KR only (2026-09-15, Logic 12.3 build 6674); their `canonical` is Apple's English
    // and is NOT measured on this host, which is why each rationale says so rather than implying a
    // reading nobody took.

    static let controlSurfacesMenuItem = LabelSet(
        canonical: "Control Surfaces",
        variants: ["컨트롤 서피스", "コントロールサーフェス", "Bedienoberflächen", "Superficies de control", "Surfaces de contrôle", "Superfici di controllo", "Superfícies de Controle", "控制表面"],
        rationale: "The `Logic Pro` menu's Control Surfaces submenu parent, matched by AXMenuItem title. All four spellings are MEASURED at AXMenuBar/AXMenuBarItem[Logic Pro]/AXMenu/AXMenuItem: en-US `Control Surfaces` and de-DE `Bedienoberflächen` in the 2026-09-12 navigation-free censuses, ko-KR `컨트롤 서피스` and ja-JP `コントロールサーフェス` in the 2026-09-05 ones."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Control%20Surfaces#value"
    )

    /// WARNING -- this string is NOT unique inside its own submenu on ko-KR OR ja-JP. The Control
    /// Surfaces submenu holds `Setup…` and `Settings…` as adjacent items; Korean renders both as
    /// `설정…` and Japanese renders both as `設定…`, and both carry the identical AXIdentifier
    /// `globalMenuItemCall:`, so neither the title nor the identifier separates them. Measured
    /// 2026-09-05 (ko-KR, ja-JP) against 2026-09-12 (en-US, de-DE); German is the only measured
    /// locale where the two differ (`Setup …` against `Einstellungen …`).
    /// A caller must therefore press a candidate and then IDENTIFY THE WINDOW THAT APPEARED --
    /// `Setup…` opens `controlSurfaceSetupWindowTitle`, `Settings…` opens a preferences dialog --
    /// and fall through to the other candidate when the wrong one opened. Choosing by ordinal is
    /// exactly the positional targeting this repository refuses.
    static let controlSurfaceSetupMenuItem = LabelSet(
        canonical: "Setup…",
        variants: ["설정…", "設定…", "Setup …", "Configuración…", "Configuration…", "Configurazione…", "Configuração…", "设置…", "设定…", "設定⋯"],
        rationale: "Opens the Control Surface Setup window. zh_CN reads 设置… on Logic 12.3 (6674) and 设定… on 13.0 (7801); both are kept. MEASURED in all four locales at AXMenuItem[Control Surfaces]/AXMenu: en-US `Setup…`, ko-KR `설정…`, ja-JP `設定…`, de-DE `Setup …` (U+0020 before the ellipsis, unlike en-US). Collides with `Settings…` on ko-KR AND ja-JP -- see the doc comment. German does not collide."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Setup%E2%80%A6#value"
    )

    /// The sibling this server must NOT mistake for `Setup…`. Present only so the collision is
    /// nameable in code and in a failure hint; nothing selects by it.
    static let controlSurfaceSettingsMenuItem = LabelSet(
        canonical: "Settings…",
        variants: ["설정…", "設定…", "Einstellungen …", "Ajustes…", "Réglages…", "Impostazioni…", "设置…", "設定⋯"],
        rationale: "The global control-surface preferences item, adjacent to `Setup…`. MEASURED in all four locales: en-US `Settings…`, ko-KR `설정…`, ja-JP `設定…`, de-DE `Einstellungen …`. Its ko-KR and ja-JP spellings are identical to `Setup…`, which is the whole reason the setup drive identifies its window rather than its menu item."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Settings%E2%80%A6#value"
    )

    static let controlSurfaceSetupWindowTitle = LabelSet(
        canonical: "Control Surface Setup",
        variants: ["컨트롤 서피스 설정", "コントロールサーフェス設定", "Bedienoberflächen-Setup", "Configuración de superficies de control", "Configuration de la surface de contrôle", "Configurazione superfici di controllo", "Configuração de Superfície de Controle", "控制表面设置", "控制表面设定", "控制表面設定"],
        rationale: "Identifies the Setup window by AXWindow title; zh_CN reads 控制表面设置 on Logic 12.3 (6674) and 控制表面设定 on 13.0 (7801), and both are kept; this is the reading that disambiguates the two ko-KR `설정…` items. ko-KR `컨트롤 서피스 설정` read live 2026-09-15 on Logic 12.3 (6674). The English canonical is Apple's documented title and is NOT measured on this host. ja-JP and de-DE unmeasured."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Control%20Surface%20Setup#value"
    )

    static let controlSurfaceNewMenuButton = LabelSet(
        canonical: "New",
        variants: ["신규", "新規", "Neu", "Nueva", "Nouveau", "Nuovo", "Novo", "新建", "新增"],
        rationale: "The Setup window's OWN menu button -- an AXMenuButton with subrole AXSegment carrying this string in AXDescription, not AXTitle, and living inside the window rather than in the application menu bar. An earlier probe enumerated only the menu bar and the window's AXButtons and concluded no install route existed; it was reading the wrong two places. ko-KR read live 2026-09-15. English canonical unmeasured on this host."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control, keyed `#mti` in Apple's own namespace; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py."
            + " Re-derived on 2026-09-26 from Apple's `New` row instead of `New#mti`: a Spanish Logic 12.3 draws this button `Nueva`, which is the `New` row's Spanish value, while `New#mti` has `Nuevo`, and with `Nuevo` the Setup route found no button in Spanish (#1004). The two rows agree in the other nine locales, and the button was read live in all ten.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/New#value"
    )

    /// The German appears TWICE, and the two differ only in the character before the ellipsis. The
    /// first is Apple's row, with U+00A0 there. The Setup window's `New` menu does not draw it that
    /// way: its AXTitle on a German Logic 12.3 read 2026-09-26 is `Installieren\u{0020}…`, with
    /// U+0020. The match is exact, so with only the row the install route found no item in German
    /// (#1004). The row stays, because it is what `derivedFrom` cites and what the offline check pins.
    static let controlSurfaceInstallMenuItem = LabelSet(
        canonical: "Install…",
        variants: ["설치…", "インストール…", "Installieren …", "Installieren …", "Instalar…", "Installer…", "Installa…", "安装…", "安裝⋯"],
        rationale: "First item of the Setup window's `New` menu, beside `Scan All Models` and `Automatic Installation`. ko-KR `설치…` read live 2026-09-15 with siblings `모든 모델 스캔` and `자동 설치`. de-DE read live 2026-09-26 as `Installieren\\u{0020}…` (U+0020), where Apple's row has U+00A0; both are carried. English canonical unmeasured on this host."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Install%E2%80%A6#value"
    )

    static let controlSurfaceInstallWindowTitle = LabelSet(
        canonical: "Install",
        variants: ["설치", "インストール", "Installieren", "Instalar", "Installer", "Installa",
                   "Instalação", "安装", "安裝"],
        rationale: "The device picker opened by the Install menu item; an AXFloatingWindow holding a"
            + " 144-row AXTable of manufacturer/model/profile/version. Apple's own Install nib keys"
            + " the window `164.title`. The ko value was read live 2026-09-15. Anchored at ko for the"
            + " same reason as the Add button: the row has no `en` on the `strings` side and English"
            + " lives in `nibstrings`.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FInstall.strings/ko/164.title#value"
    )

    static let oscConnectAlertButton = LabelSet(
        canonical: "Connect",
        variants: ["연결", "接続", "Verbinden", "Conectar", "Se connecter", "Connecter", "Connetti", "连接", "連接"],
        rationale: "The accepting button of Logic's \"OSC app … wants to connect to Logic Pro\" alert, raised the first"
            + " time an OSC surface presses a control (#1906). The alert text and both buttons are rows of"
            + " Logic.framework Localizable.strings. Matched exactly, so the refusing `Don’t Connect` button never matches.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Connect#value"
    )

    static let controlSurfaceAddButton = LabelSet(
        canonical: "Add",
        variants: ["추가", "追加", "Hinzufügen", "Añadir", "Ajouter", "Aggiungi", "Adicionar", "添加",
                   "加入"],
        rationale: "Commits the Install window's selected row. Apple's own Install nib keys this button"
            + " `100173.title`, which is the row that MEANS this control -- `Add` also resolves in"
            + " Localizable.strings and in three MA frameworks, and none of those is this button. The"
            + " ko value is what was read live 2026-09-15 beside the scan buttons. The reference names"
            + " the `strings` side ANCHORED AT ko because the row has no `en` there; English lives in"
            + " `nibstrings` under the same key, the split #895 established, so `Add` itself is the"
            + " one member this derivation does not verify.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FInstall.strings/ko/100173.title#value"
    )

    static let controlSurfaceOutputPortLabel = LabelSet(
        canonical: "Output Port",
        variants: ["출력 포트", "出力ポート", "Output-Port", "Puerto de salida", "Port de sortie", "Porta di uscita", "Porta de saída", "输出端口", "輸出埠"],
        rationale: "Labels the popup carrying the device's MIDI destination. The label and the control are"
            + " siblings, which is how the popup is found without an index. Apple's row; the ko value"
            + " was read live 2026-09-15. The colon is drawn by the form and not stored (`field_label`"
            + " in docs/canon/DECORATION-RULES.json), so the match is `.prefix`.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Output%20Port#value"
    )

    static let controlSurfaceInputPortLabel = LabelSet(
        canonical: "Input Port",
        variants: ["입력 포트", "入力ポート", "Input-Port", "Puerto de entrada", "Port d’entrée", "Porta di ingresso", "Porta de entrada", "输入端口", "輸入埠"],
        rationale: "Labels the popup carrying the device's MIDI source. It defaults to the ALL-sources"
            + " value after an install, which already includes this server's port -- so a run that"
            + " only checks the input port can read as bound while the output port is still off and"
            + " nothing reaches Logic. Apple's row; the ko value was read live 2026-09-15. The colon"
            + " is drawn by the form and not stored (`field_label` in"
            + " docs/canon/DECORATION-RULES.json), so the match is `.prefix`.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Input%20Port#value"
    )

    static let controlSurfaceModelLabel = LabelSet(
        canonical: "Model",
        variants: ["모델", "モデル", "Modell", "Modelo", "Modèle", "Modello", "Modelo", "型号", "模型"],
        rationale: "Labels the AXStaticText naming the installed device model, which is how this server"
            + " confirms an install landed rather than trusting the Add button's return code. Apple's"
            + " row; the ko value is what was read live 2026-09-15 beside `Mackie Control`. The window"
            + " DRAWS the trailing colon -- docs/canon/DECORATION-RULES.json says a `field_label` may"
            + " carry `:` and Logic's table holds the bare name -- so the comparison is `.prefix` and"
            + " this set carries Apple's bytes rather than nine hand-typed spellings with a colon"
            + " stuck on.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Model#value"
    )

    static let exportMenuItem = LabelSet(
        canonical: "Export",
        variants: ["내보내기", "書き出す", "Exportieren", "Exportar", "Exporter", "Esporta", "导出", "輸出"],
        rationale: "File submenu title measured in English and Korean; a locale without one of these labels is refused as an unmeasured stem-export menu label. Japanese added 2026-09-07 by aligning the en-US and ja-JP navigation-free censuses of 2026-09-05 (#795): 1005 of 1031 rows align as matching blocks, and this label's element was read at File > Export. German read 2026-09-12 by aligning the en-US and de-DE navigation-free censuses of that day (#876): 1986 aligned pairs with 13 base and 2 target rows unplaced, and this label's string was read off a de-DE element whose AX role its own name requires."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control, keyed `#mti` in Apple's own namespace; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Export%23mti#value"
    )

    /// #369: File > Export > All Tracks as Audio Files… — the only measured leaf that reaches the
    /// one-file-per-track export panel. Exact labels deliberately distinguish all three audio-file
    /// entries that share the rest of their wording. English identifies the target with `All Tracks`,
    /// rather than the selection-rewritten singular `1 Track as Audio File…` or a `Selected…` range
    /// entry. Korean identifies it with `모든 트랙을`, rather than `1개의 트랙을` or `선택 범위를`.
    /// The discriminator is therefore locale-specific: the English word `selected` is not assumed to
    /// exist in Korean. Only these English and Korean forms are measured; other locales must refuse
    /// as an unmeasured all-tracks-audio-file label instead of falling back to keyword matching.
    static let allTracksAsAudioFilesMenuItem = LabelSet(
        canonical: "All Tracks as Audio Files…",
        variants: ["모든 트랙을 오디오 파일로…", "すべてのトラックをオーディオファイルとして…", "Alle Spuren als Audiodateien …", "Todas las pistas como archivos de audio…", "Toutes les pistes en fichiers audio…", "Tutte le tracce come file audio…", "Todas as Pistas como Arquivos de Áudio…", "所有轨道为音频文件…", "所有音軌為音訊檔案⋯"],
        rationale: "Measured all-tracks audio-file export leaf: EN uses `All Tracks` against singular/Selected entries; KO uses `모든 트랙을` against `1개의 트랙을` and `선택 범위를`. Japanese added 2026-09-07 by aligning the en-US and ja-JP navigation-free censuses of 2026-09-05 (#795): 1005 of 1031 rows align as matching blocks, and this label's element was read at File > Export > All Tracks as Audio Files…. German read 2026-09-12 by aligning the en-US and de-DE navigation-free censuses of that day (#876): 1986 aligned pairs with 13 base and 2 target rows unplaced, and this label's string was read off a de-DE element whose AX role its own name requires."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/All%20Tracks%20as%20Audio%20Files%E2%80%A6#value"
    )

    /// #1692: Edit > Repeat, the submenu that holds the region duplicate (Repeat > Once).
    static let editRepeatMenuItem = LabelSet(
        canonical: "Repeat",
        variants: ["반복", "Wiederholen", "Repetir", "Répéter", "Ripeti", "リピート", "重复", "重複"],
        rationale: "Edit menu submenu holding Once and Multiple…. Read off the Edit menu in the Logic 13.0 (7801) navigation-free censuses of 2026-11-18 (en-US, ko-KR) and 2026-11-20 (the other eight); in each it is the one top-level Edit item with that title. German Wiederholen is also the stem of the Redo row, which reads Wiederholen nicht möglich or Wiederholen: …, so the match is exact, never contains.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Repeat#value"
    )

    /// #1692: Edit > Repeat > Once. Repeats the selected regions once, right after themselves.
    static let editRepeatOnceMenuItem = LabelSet(
        canonical: "Once",
        variants: ["한 번", "Einmal", "Una vez", "Une fois", "Una volta", "1回", "Uma Vez", "一次", "1 次"],
        rationale: "Leaf of Edit > Repeat that duplicates the region selection once. Read off the Edit menu in the Logic 13.0 (7801) navigation-free censuses of 2026-11-18 (en-US, ko-KR) and 2026-11-20 (the other eight); its identifier is the shared localMenuItemAction:, so the title is the only thing that tells it from Multiple….",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Once#value"
    )

    static let editSplitMenuItem = LabelSet(
        canonical: "Split",
        variants: ["분할", "Teilen", "Div.", "Scinder", "Suddividi", "分割", "Dividir", "拆分", "分段"],
        rationale: "Edit menu submenu holding Regions at Playhead. Read off the Logic 13.0 (7801) navigation-free menu censuses of 2026-12-12 in all ten languages; its identifier names the dispatcher, not the item, so the title is what tells it from its neighbours.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Split#value"
    )

    static let editSplitAtPlayheadMenuItem = LabelSet(
        canonical: "Regions at Playhead",
        variants: ["리전을 재생헤드에서", "Region(en) an Abspielposition", "Pasajes por cursor de reproducción", "Régions à l’emplacement de la tête de lecture", "Regioni alla testina di riproduzione", "リージョンを再生ヘッド位置で", "Regiões no Cursor de Reprodução", "播放头处的片段", "播放磁頭處的區段"],
        rationale: "Leaf of Edit > Split: splits the selected regions at the playhead. Read off the Logic 13.0 (7801) navigation-free menu censuses of 2026-12-12 in all ten languages; its identifier names the dispatcher, not the item, so the title is what tells it from its neighbours.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Regions%20at%20Playhead#value"
    )

    static let bounceRegionsInPlaceMenuItem = LabelSet(
        canonical: "Regions in Place…",
        variants: ["리전 바운스 후 대치…", "リージョンを所定の場所に…", "Regionen an gleicher Stelle bouncen …", "Pasajes in situ…", "Régions en place…", "Regioni in posizione…", "Regiões in Loco…", "原位片段…", "原處區段⋯"],
        rationale: "Leaf of File > Bounce: opens the sheet that renders the selected regions. Read off the Logic 13.0 (7801) navigation-free menu censuses of 2026-12-12 in all ten languages; its identifier names the dispatcher, not the item.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Regions%20in%20Place%E2%80%A6#value"
    )
    static let tracksAutomationButtonHelp = LabelSet(
        canonical: "Show/Hide Automation",
        variants: ["오토메이션 보기/가리기", "オートメーションを表示/非表示", "Automation ein-/ausblenden", "Mostrar/ocultar automatización", "Afficher/Masquer l’automation", "Mostra/nascondi automazione", "Mostrar/Ocultar Automação", "显示/隐藏自动化", "顯示/隱藏自動混音"],
        rationale: "Start of the help tag of the automation button in the Tracks area's toolbar, an AXCheckBox without title, description or identifier; its shortcut follows. Read in ko on Logic 13.0 on 2026-12-23.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Show%2FHide%20Automation#value"
    )
    static let openStepEditorMenuItem = LabelSet(
        canonical: "Open Step Editor",
        variants: ["스텝 편집기 열기", "ステップエディタを開く", "Schritteditor öffnen …", "Abrir Editor de pasos", "Ouvrir l’éditeur pas à pas", "Apri editor step", "Abrir Editor de Passos", "打开逐步编辑器", "打開循步編輯器"],
        rationale: "Window > Open Step Editor. Read off the Logic 13.0 (7801) navigation-free menu censuses of 2026-12-12 in all ten languages; its identifier names the dispatcher, not the item.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Open%20Step%20Editor#value"
    )
    static let stepEditorWindowTitle = LabelSet(
        canonical: "Step Editor",
        variants: ["스텝 편집기", "ステップエディタ", "Schritteditor", "Editor de pasos", "Éditeur pas à pas", "Editor degli step", "Editor de Passos", "逐步编辑器", "循步編輯器"],
        rationale: "Last part of the Step Editor window's title, '<project> - <region> - Step Editor'. Read in ko on Logic 13.0 on 2026-12-23.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/StrTabBtnLabel%7C%7C%7CStep%20Editor#value"
    )
    static let pianoRollEditorTab = LabelSet(
        canonical: "Piano Roll",
        variants: ["피아노 롤", "ピアノロール", "Pianorolle", "Editor de teclado", "Partition défilante", "Piano roll", "钢琴卷帘", "鋼琴捲簾"],
        rationale: "Tab of the editor pane, an AXRadioButton that this text describes. Read in ko on Logic 13.0 on 2026-12-23.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/StrTabBtnLabel%7C%7C%7CPiano%20Roll#value"
    )
    static let scoreEditorTab = LabelSet(
        canonical: "Score",
        variants: ["악보", "スコア", "Notation", "Partitura", "Partition", "乐谱", "樂譜"],
        rationale: "Tab of the editor pane, an AXRadioButton that this text describes. Read in ko on Logic 13.0 on 2026-12-23.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/StrTabBtnLabel%7C%7C%7CScore#value"
    )
    static let tracksFunctionsControl = LabelSet(
        canonical: "Functions",
        variants: ["기능", "機能", "Funkt.", "Funciones", "Fonct.", "Funzioni", "Funções", "功能"],
        rationale: "The Tracks area's local Functions menu, an AXMenuButton that this text describes. Read in ko on Logic 13.0 on 2026-12-23.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Functions%23Abb#value"
    )
    static let tracksFunctionsControlFullName = LabelSet(
        canonical: "Functions",
        variants: ["기능", "機能", "Funktionen", "Funciones", "Fonctions", "Funzioni", "Funções", "功能"],
        rationale: "The unabbreviated name of the Tracks area's local Functions menu; only German and French shorten it.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Functions%23mti#value"
    )
    static let normalizeRegionGainMenuItem = LabelSet(
        canonical: "Normalize Region Gain…",
        variants: ["리전 게인 노멀라이즈…", "リージョンのゲインをノーマライズ…", "Regionspegel normalisieren …", "Normalizar ganancia de pasaje…", "Normaliser le gain de la région…", "Normalizza guadagno regione…", "Normalizar Ganho da Região…", "正常化片段增益…", "標準化區段增益⋯"],
        rationale: "Item of the Functions menu of the Tracks area; opens the panel for the selected audio regions. Read in ko on Logic 13.0 on 2026-12-23.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Normalize%20Region%20Gain%E2%80%A6#value"
    )
    static let editBounceOrJoinMenuItem = LabelSet(
        canonical: "Bounce or Join",
        variants: ["바운스 또는 결합", "Bouncen oder verbinden", "Bounce o unir", "Bounce ou joindre", "Esegui bounce o unisci", "バウンスまたは結合", "Renderizar ou Unir", "并轨或接合", "併軌或結合"],
        rationale: "Edit menu submenu holding Join. Read off the Logic 13.0 (7801) navigation-free menu censuses of 2026-12-12 in all ten languages; its identifier names the dispatcher, not the item, so the title is what tells it from its neighbours.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Bounce%20or%20Join#value"
    )

    static let editJoinMenuItem = LabelSet(
        canonical: "Join",
        variants: ["결합", "Verbinden", "Unir", "Relier", "Unisci", "結合", "接合"],
        rationale: "Leaf of Edit > Bounce or Join: joins the selected regions, not Join per Tracks. Read off the Logic 13.0 (7801) navigation-free menu censuses of 2026-12-12 in all ten languages; its identifier names the dispatcher, not the item, so the title is what tells it from its neighbours.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Join#value"
    )

    static let trackOtherMenuItem = LabelSet(
        canonical: "Other",
        variants: ["기타", "Andere", "Otros", "Autre", "Altro", "その他", "Outras", "其他"],
        rationale: "Track menu submenu holding the duplicate commands. Read off the Logic 13.0 (7801) navigation-free menu censuses of 2026-12-12 in all ten languages; its identifier names the dispatcher, not the item, so the title is what tells it from its neighbours.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Other#value"
    )

    static let newTrackWithDuplicateSettingsMenuItem = LabelSet(
        canonical: "New Track With Duplicate Settings",
        variants: ["설정을 복제한 새로운 트랙", "Neue Spur (Einstellung duplizieren)", "Nueva pista con ajustes duplicados", "Nouvelle piste avec une copie des réglages", "Nuova traccia con impostazioni duplicate", "設定の複製を使った新規トラック", "Nova Pista com Ajustes Duplicados", "使用重复设置新建轨道", "套用重複設定新增音軌"],
        rationale: "Leaf of Track > Other: a new track with the selected track's settings and no content. Read off the Logic 13.0 (7801) navigation-free menu censuses of 2026-12-12 in all ten languages; its identifier names the dispatcher, not the item, so the title is what tells it from its neighbours.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/New%20Track%20With%20Duplicate%20Settings#value"
    )

    static let allMIDITracksAsMIDIFileMenuItem = LabelSet(
        canonical: "All MIDI Tracks as MIDI File…",
        variants: ["모든 MIDI 트랙을 MIDI 파일로…", "すべてのMIDIトラックをMIDIファイルとして…", "Alle MIDI-Spuren als MIDI-Datei\u{00A0}…", "Todas las pistas MIDI como archivo MIDI…", "Toutes les pistes MIDI en fichiers MIDI…", "Tutte le tracce MIDI come file MIDI…", "Todas as Pistas de MIDI como Arquivo de MIDI…", "所有 MIDI 轨道为 MIDI 文件…", "將所有 MIDI 音軌轉換為 MIDI 檔案⋯"],
        rationale: "Whole-project MIDI export leaf, distinct from Selection as MIDI and the separate Export All MIDI Tracks key-command name. The Korean leaf was observed in the native File > Export menu; the remaining spellings are derived from this installed menu row, not additional live qualifications.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/All%20MIDI%20Tracks%20as%20MIDI%20File%E2%80%A6#value"
    )

    /// #369: controls inside the per-track stem-export panel. The panel's own
    /// window title is the OS Open-panel string, so it is not a usable signal.
    static let oneFilePerTrackPopupValue = LabelSet(
        canonical: "One File per Track",
        variants: ["트랙당 하나의 파일", "トラックごとに1ファイル", "Eine Datei pro Spur", "Un archivo por pista", "Un fichier par piste", "Un file per traccia", "Um Arquivo por Pista", "每个轨道一个文件", "每個音軌一個檔案"],
        rationale: "Measured from the live stem-export panel on 2026-09-01; the panel window title is the OS Open-panel string and is therefore not a usable signal."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://nibstrings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FBounceInPlace.strings/en/7B5-NP-XpR.title#value"
    )

    static let stemExportCommitButton = LabelSet(
        canonical: "Export",
        variants: ["내보내기", "書き出す", "Exportieren", "Exportar", "Exporter", "Esporta", "导出", "輸出"],
        rationale: "Measured from the live stem-export panel on 2026-09-01; the panel window title is the OS Open-panel string and is therefore not a usable signal."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control, keyed `#mti` in Apple's own namespace; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Export%23mti#value"
    )

    static let stemExportDismissButton = LabelSet(
        canonical: "Cancel",
        variants: ["취소", "キャンセル", "Abbrechen", "Cancelar", "Annuler", "Annulla", "取消"],
        rationale: "Measured from the live stem-export panel on 2026-09-01; the panel window title is the OS Open-panel string and is therefore not a usable signal."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://nibstrings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FAddSelToArrange.strings/en/100050.title#value"
    )

    /// #369: The transient progress window title is rendered with an ordinary
    /// space in some locales and a NO-BREAK SPACE in Korean. Keep the measured
    /// product label in locale policy rather than scattering a literal through
    /// the export driver.
    ///
    /// `Logic\u{00A0}Pro` is carried beside the row because that is what the window draws: its
    /// AXTitle read 2026-09-26 on Logic 12.3 has U+00A0 in de-DE, es-ES, fr-FR and ko-KR alike (#993).
    /// `progressWindowTitleMatches` folds whitespace before matching, so it matches that title
    /// without the variant; the variant makes the set itself hold the drawn spelling, so a caller that matches the
    /// set directly does not depend on that fold. The row stays, because it is what `derivedFrom`
    /// cites and what the offline check pins.
    static let stemExportProgressWindowTitle = LabelSet(
        canonical: "Logic Pro",
        variants: ["Logic\u{00A0}Pro"],
        rationale: "Measured on the live Korean progress dialog on 2026-09-02 as `Logic\\u{00A0}Pro`; whitespace is normalized only for this product-title rendering."
            + " Read again 2026-09-26 in de-DE, es-ES, fr-FR and ko-KR: every one draws `Logic\\u{00A0}Pro` (U+00A0), which is now a member beside the row."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Logic%20Pro#value"
    )

    static func progressWindowTitleMatches(_ title: String) -> Bool {
        let normalized = String(title.map { $0.isWhitespace ? " " : $0 })
        // The dialog is titled with the app's name, so Creator Studio's name counts too (#1546).
        return stemExportProgressWindowTitle.matches(normalized) || LogicProTarget.isLogicProcessName(normalized)
    }

    static let editMenuBar = LabelSet(
        canonical: "Edit",
        variants: ["편집", "編集", "Bearbeiten", "Edición", "Édition", "Modifica", "Editar", "编辑", "編輯"],
        rationale: "Undo is menu-only in the rollback path; post-undo inventory readback verifies outcome. German read 2026-09-12 by aligning the en-US and de-DE navigation-free censuses of that day (#876): 1986 aligned pairs with 13 base and 2 target rows unplaced, and this label's string was read off a de-DE element whose AX role its own name requires. Extended on 2026-09-16 from the row Apple keys this menu title under -- Apple suffixes menu titles `#mti` and all 48 such keys carry all ten locales -- so every language Logic ships is covered. The reference and its value are cited in docs/observations/2026-09-16-seven-languages-reported-unknown.json. The variants read off running Logics before this change are each one of that row's own values -- nothing measured was dropped, and nothing was typed.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Edit%23mti#value"
    )

    /// #304: Edit > Tempo > Show Tempo List. These are the only Tempo-menu labels this surface
    /// may actuate. They were read from a live Korean Logic Pro 12.3 on 2026-09-02, where the
    /// complete path was `편집 > 템포 > 템포 목록 보기` and opened a fully-classified AXTable.
    static let tempoMenuItem = LabelSet(
        canonical: "Tempo",
        variants: ["템포", "テンポ", "Ritmo", "Andamento", "速度", "拍速"],
        rationale: "Measured 2026-09-02 on live Logic Pro 12.3 ko-KR as the Edit-menu submenu `템포`."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control, keyed `#mti` in Apple's own namespace; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Tempo%23mti#value"
    )

    static let showTempoListMenuItem = LabelSet(
        canonical: "Show Tempo List",
        variants: ["템포 목록 보기", "Tempoliste einblenden", "テンポリストを表示", "Mostrar lista de tempo", "Afficher la liste du tempo", "Mostra “Elenco ritmo”", "Mostrar Lista de Andamentos", "显示速度列表", "顯示拍速列表"],
        rationale: "Measured 2026-09-02 on live Logic Pro 12.3 ko-KR: opens the Tempo List table. German read 2026-09-12 by aligning the en-US and de-DE navigation-free censuses of that day (#876): 1986 aligned pairs with 13 base and 2 target rows unplaced, and this label's string was read off a de-DE element whose AX role its own name requires."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Show%20Tempo%20List#value"
    )

    static let tempoListColumnTempo = LabelSet(
        canonical: "Tempo", variants: ["템포", "テンポ", "Ritmo", "Andamento", "速度", "拍速"],
        rationale: "Tempo List second column, measured on Logic 13.0 (7801), LB-191.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Tempo#value"
    )

    static let tempoListColumnSMPTEPosition = LabelSet(
        canonical: "SMPTE Position",
        variants: ["SMPTE 위치", "SMPTE位置", "SMPTE-Position", "Posición SMPTE", "Position SMPTE", "Posizione SMPTE", "Posição no SMPTE", "SMPTE 位置"],
        rationale: "Tempo List third column, measured on Logic 13.0 (7801), LB-191.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/SMPTE%20Position#value"
    )

    static let tempoListSegment = LabelSet(
        canonical: "Segment %ld",
        variants: ["セグメント%ld", "Segmento %ld", "Segment %ld", "片段 %ld", "段落 %ld"],
        rationale: "Tempo List digit slider AXDescription template from MAToolKit, also shipped by MAToolKitHighLevel. Derived on Logic 13.0.1 (7801.111.1).",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAToolKit.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Segment%20%25ld#value"
    )

    static let tempoListColumns = [eventListColumnPosition, tempoListColumnTempo, tempoListColumnSMPTEPosition]

    /// The Tempo List's independent count witness. On the measured Korean build its AXStaticText
    /// has AXDescription `항목 수` and value `1개의 이벤트`; the reader compares that count with
    /// the AXRow count and refuses a disagreement rather than publishing a shorter list.
    static let tempoListNumberOfItemsLabel = LabelSet(
        canonical: "Number of Items",
        variants: ["항목 수", "項目数", "Anzahl der Objekte", "Número de ítems", "Nombre d’éléments", "Numero di elementi", "Número de Itens", "项目数", "項目數量"],
        rationale: "Measured 2026-09-02 on live Logic Pro 12.3 ko-KR as AXDescription `항목 수` on the Tempo List event-count AXStaticText."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Number%20of%20Items#value"
    )

    /// #519: the Navigate menu bar item. All three labels are MEASURED, none translated.
    ///
    /// `移動` was read off a live Logic 12.3 running `AppleLanguages=ja` on 2026-08-17. It is worth
    /// naming explicitly because a plausible translation gives `ナビゲート`, and Logic does not use that
    /// — so a reader who "corrects" this to the obvious word breaks Japanese silently. (An earlier
    /// revision of this comment said no Japanese form had been measured, which was stale and pointed
    /// a future editor straight at deleting the measured label.)
    static let navigateMenuBar = LabelSet(
        canonical: "Navigate",
        variants: ["탐색", "移動", "Navigieren", "Navegar", "Naviguer", "Navigazione", "浏览", "導覽"],
        rationale: "Top-level menu titles expose no stable AXIdentifier in Logic. German read 2026-09-12 by aligning the en-US and de-DE navigation-free censuses of that day (#876): 1986 aligned pairs with 13 base and 2 target rows unplaced, and this label's string was read off a de-DE element whose AX role its own name requires. Extended on 2026-09-16 from the row Apple keys this menu title under -- Apple suffixes menu titles `#mti` and all 48 such keys carry all ten locales -- so every language Logic ships is covered. The reference and its value are cited in docs/observations/2026-09-16-seven-languages-reported-unknown.json. The variants read off running Logics before this change are each one of that row's own values -- nothing measured was dropped, and nothing was typed.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Navigate%23mti#value"
    )

    /// #519: the Track menu bar item.
    ///
    /// All three labels were already in the tree, as three hard-coded strings inside
    /// `clickTrackMenu` — `"트랙"`, `"Track"` and `"トラック"`, the last carrying its own comment that it
    /// was measured on Logic 12.3 with `AppleLanguages=ja` and is a third spelling rather than a
    /// variant. Moving them here does not add a measurement; it puts them where the next measured
    /// language can join them instead of becoming a fourth element in a literal array.
    static let assignTrackColor = LabelSet(
        canonical: "Assign Track Color…",
        variants: ["Spurfarbe zuweisen\u{00A0}…", "トラックカラーを割り当て…", "分配轨道颜色…", "Asignar color de pista…", "Assegna colore traccia…", "트랙 색상 할당…", "指定音軌顏色⋯", "Attribuer une couleur de piste…", "Atribuir Cor à Pista…"],
        rationale: "Track menu item in the 2026-12-12 English and Korean navigation-free censuses.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Assign%20Track%20Color%E2%80%A6#value"
    )

    static let colorsWindowMenuItem = LabelSet(
        canonical: "Colors",
        variants: ["색상", "カラー", "Farben", "Colores", "Couleurs", "Colori", "Cores", "颜色", "顏色"],
        rationale: "Colors palette command under View in all ten Logic 13.0 menu censuses. The globalMenuItemCall: identifier is shared.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Colors#value"
    )

    static let trackColorWindow = LabelSet(
        canonical: "Color",
        variants: ["Farbe", "カラー", "颜色", "Colore", "색상", "顏色", "Couleur", "Cor", "Farben", "Colors", "Colores", "Colori", "Couleurs", "Cores"],
        rationale: "Logic track colour palette window (#448), also identified by its 96 swatches.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Color#value",
        alsoDerivedFrom: ["logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Colors#value"]
    )

    static let trackMenuBar = LabelSet(
        canonical: "Track",
        variants: ["트랙", "トラック", "Spur", "Pista", "Piste", "Traccia", "轨道", "音軌"],
        rationale: "Top-level menu titles expose no stable AXIdentifier in Logic. German read 2026-09-12 by aligning the en-US and de-DE navigation-free censuses of that day (#876): 1986 aligned pairs with 13 base and 2 target rows unplaced, and this label's string was read off a de-DE element whose AX role its own name requires. Extended on 2026-09-16 from the row Apple keys this menu title under -- Apple suffixes menu titles `#mti` and all 48 such keys carry all ten locales -- so every language Logic ships is covered. The reference and its value are cited in docs/observations/2026-09-16-seven-languages-reported-unknown.json. The variants read off running Logics before this change are each one of that row's own values -- nothing measured was dropped, and nothing was typed.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Track%23mti#value"
    )

    static let trackHideControl = LabelSet(
        canonical: "Hide Track",
        variants: ["트랙 가리기", "トラックを非表示", "Spur ausblenden", "Ocultar pista", "Masquer la piste", "Nascondi traccia", "隐藏轨道", "隱藏音軌"],
        rationale: "Per-track Hide checkbox description observed in English Logic 12.3. Values read from Apple's Hide Track row in all ten locales (Spanish and Portuguese share a value). A zero value is only a visibility witness, not track identity or all-language native qualification.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Hide%20Track#value"
    )

    static let toggleHideViewMenuItem = LabelSet(
        canonical: "Toggle Hide View",
        variants: ["보기 가리기 토글", "非表示を切り替え", "„Spuren ausblenden“ ein-/ausschalten", "Activar/desactivar vista oculta", "Ouvrir/Fermer l’affichage", "Mostra/nascondi vista", "Ativar/Desativar Ocultar Visualização", "开关隐藏视图", "切換隱藏顯示區"],
        rationale: "Track menu leaf observed in English Logic 12.3. All ten strings were read from Apple's Toggle Hide View row; static derivation is not all-language native qualification. Only exact, unique physical menu custody authorizes the temporary hidden-view action.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Toggle%20Hide%20View#value"
    )

    /// #448 — Track > Sort Tracks By. Measured on 2026-09-02 on Logic Pro
    /// 12.3 with a Korean UI as `트랙 › 트랙을 다음으로 정렬`. The menu bar is
    /// only partly localized: derived aliases locate the submenu, but the
    /// mutating sort verifier separately requires the exact measured leaf title.
    static let sortTracksByMenuItem = LabelSet(
        canonical: "트랙을 다음으로 정렬",
        variants: ["Sort Tracks by", "トラックを並べ替える", "Spuren sortieren nach", "Ordenar pistas por", "Trier les pistes par", "Ordina tracce per", "轨道排序方式", "按以下方式排列音軌"],
        rationale: "Measured 2026-09-02 on Korean Logic Pro 12.3: Track > Sort Tracks By submenu title. No other locale is measured; never translate this menu label."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Sort%20Tracks%20by#value"
    )

    static let sortTracksMenuPath = MenuPath(
        bar: trackMenuBar,
        item: sortTracksByMenuItem
    )

    /// Exact English Track > Sort Tracks by leaf titles from the 2026-09-05
    /// and 2026-09-12 en-US arrange-menu censuses, reconfirmed live 2026-10-09.
    /// In particular, these leaves use singular "Channel" and "Name", unlike
    /// the plural strings belonging to the cited derived rows. No other locale
    /// or spelling is authorized by this measurement.
    static let measuredEnglishTrackSortLabels: [TrackSortCriterion: String] = [
        .midiChannel: "MIDI Channel",
        .audioChannel: "Audio Channel",
        .outputChannel: "Output Channel",
        .instrumentName: "Instrument Name",
        .trackName: "Track Name",
        .used: "Used, Unused",
        .creationDate: "Creation Date",
    ]

    // Logic.framework Localizable.strings, singular menu rows Track Name and
    // Instrument Name, plus Undo %@ applied to Sort Tracks#und. The #acc
    // plurals name other controls. Verify the actual leaf before every press.
    // Audio Channel: read from the open menu in each language (arrange-menu censuses of 2026-12-12).
    static let sortNameTitles: [String: (track: String, instrument: String, audio: String, action: String)] = [
        "en-US": ("Track Name", "Instrument Name", "Audio Channel", "Sort Tracks"),
        "ko-KR": ("트랙 이름", "악기 이름", "오디오 채널", "트랙 정렬"),
        "ja-JP": ("トラック名", "音源名", "オーディオチャンネル", "トラックを並べ替え"),
        "de-DE": ("Spurname", "Instrumentname", "Audiokanal", "Spuren sortieren"),
        "es-ES": ("Nombre de pista", "Nombre de instrumento", "Canal de audio", "ordenación de pistas"),
        "fr-FR": ("Nom de la piste", "Nom d’instrument", "Canal audio", "Trier les pistes"),
        "it-IT": ("Nome traccia", "Nome strumento", "Canale audio", "Ordina tracce"),
        "pt-BR": ("Nome da Pista", "Nome do instrumento", "Canal de Áudio", "Ordenar Pistas"),
        "zh-CN": ("轨道名称", "乐器名称", "音频通道", "对轨道排序"),
        "zh-TW": ("音軌名稱", "樂器名稱", "聲道", "排序音軌"),
    ]

    static func sortUndoTitle(_ locale: String) -> String? {
        guard let names = sortNameTitles[locale],
              let index = topLevelMenuTitlesByLocale.firstIndex(where: { $0.locale == locale }),
              undoMenuItemPrefix.labels.indices.contains(index) else { return nil }
        return undoMenuItemPrefix.labels[index].replacingOccurrences(of: "%@", with: names.action)
    }

    static let sortTracksByMIDIChannelMenuItem = LabelSet(
        canonical: "MIDI 채널",
        variants: ["MIDI Channel", "MIDI Channels", "MIDIチャンネル", "MIDI-Kanäle", "Canales MIDI", "Canaux MIDI", "Canali MIDI", "Canais de MIDI", "MIDI 通道", "MIDI 聲道", "MIDI-Kanal", "Canal MIDI", "Canale MIDI", "Canal de MIDI"],
        rationale: "Measured 2026-09-02 on Korean Logic Pro 12.3 as a Track > Sort Tracks By leaf. The arrange menu census also records singular sort titles in German, Spanish, French, Italian and Brazilian Portuguese."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control, keyed `#mti` in Apple's own namespace; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py. The singular English sort leaf was independently read in the en-US arrange-menu censuses and reconfirmed live 2026-10-09; the plural derived value remains retained.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/MIDI%20Channels%23mti#value"
    )

    static let sortTracksByAudioChannelMenuItem = LabelSet(
        canonical: "오디오 채널",
        variants: ["Audio Channel", "オーディオチャンネル", "Audiokanal", "Canal de audio", "Canal audio", "Canale audio", "Canal de Áudio", "音频通道", "聲道"],
        rationale: "Measured 2026-09-02 on Korean Logic Pro 12.3 as a Track > Sort Tracks By leaf; no other locale is measured."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Audio%20Channel#value"
    )

    static let sortTracksByOutputChannelMenuItem = LabelSet(
        canonical: "출력 채널",
        variants: ["Output Channel", "出力チャンネル", "Output-Kanal", "Canal de salida", "Canal de sortie", "Canale di uscita", "Canal de Saída", "输出通道", "輸出聲道"],
        rationale: "Measured 2026-09-02 on Korean Logic Pro 12.3 as a Track > Sort Tracks By leaf; no other locale is measured."
            + " Extended on 2026-09-18 to every locale Logic ships by reading the row Apple keys this control, the same row its siblings `sortTracksByInstrumentNameMenuItem` and `sortTracksByUsedMenuItem` were derived from on 2026-09-16; those two were extended and these three were left behind, so the Korean canonical was the ONLY value and the menu could not be found in English. Nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Output%20Channel#value"
    )

    static let sortTracksByInstrumentNameMenuItem = LabelSet(
        canonical: "악기 이름",
        variants: ["Instrument Name", "Instrument Names", "音源名", "Instrumentennamen", "Nombres de instrumento", "Noms des instruments", "nomi strumenti", "Nomes dos Instrumentos", "乐器名称", "樂器名稱", "Instrumentname", "Nombre de instrumento", "Nom d’instrument", "Nome strumento", "Nome do instrumento"],
        rationale: "Measured 2026-09-02 on Korean Logic Pro 12.3 as a Track > Sort Tracks By leaf. The arrange menu census also records singular sort titles in German, Spanish, French, Italian and Brazilian Portuguese."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control, keyed `#acc` in Apple's own namespace; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py. The singular English sort leaf was independently read in the en-US arrange-menu censuses and reconfirmed live 2026-10-09; the plural derived value remains retained.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Instrument%20Names%23acc#value"
    )

    static let sortTracksByTrackNameMenuItem = LabelSet(
        canonical: "트랙 이름",
        variants: ["Track Name", "トラック名", "Spurname", "Nombre de pista", "Nom de la piste", "Nome traccia", "Nome da Pista", "轨道名称", "音軌名稱"],
        rationale: "Measured 2026-09-02 on Korean Logic Pro 12.3 as a Track > Sort Tracks By leaf; no other locale is measured."
            + " Extended on 2026-09-18 to every locale Logic ships by reading the row Apple keys this control, the same row its siblings `sortTracksByInstrumentNameMenuItem` and `sortTracksByUsedMenuItem` were derived from on 2026-09-16; those two were extended and these three were left behind, so the Korean canonical was the ONLY value and the menu could not be found in English. Nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Track%20Name#value"
    )

    static let sortTracksByUsedMenuItem = LabelSet(
        canonical: "사용 여부",
        variants: ["Used, Unused", "使用、不使用", "Benutzt, Unbenutzt", "En uso, Sin usar", "Utilisé/Inutilisé", "Usate, non usate", "Usadas, Não Usadas", "已使用, 未使用", "已使用、未使用"],
        rationale: "Measured 2026-09-02 on Korean Logic Pro 12.3 as a Track > Sort Tracks By leaf; no other locale is measured."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Used%2C%20Unused#value"
    )

    static let sortTracksByCreationDateMenuItem = LabelSet(
        canonical: "생성일",
        variants: ["Creation Date", "作成日", "Erstellungsdatum", "Fecha de creación", "Date de création", "Data di creazione", "Data de Criação", "创建日期", "製作日期"],
        rationale: "Measured 2026-09-02 on Korean Logic Pro 12.3 as a Track > Sort Tracks By leaf; no other locale is measured."
            + " Extended on 2026-09-18 to every locale Logic ships by reading the row Apple keys this control, the same row its siblings `sortTracksByInstrumentNameMenuItem` and `sortTracksByUsedMenuItem` were derived from on 2026-09-16; those two were extended and these three were left behind, so the Korean canonical was the ONLY value and the menu could not be found in English. Nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Creation%20Date#value"
    )

    /// #519: File > Save As…
    ///
    /// The English label was MEASURED on 2026-08-19 by enumerating the File menu on a live Logic
    /// 12.3 — the trailing character is a real ellipsis, not three dots, and matching on "Save As"
    /// alone would also hit "Save A Copy As…" and "Save as Template…", both of which sit two rows
    /// away in the same menu.
    ///
    /// The Korean variant is carried over from the literal it replaces in
    /// `AccessibilityChannel+Project.swift`, where it shipped as one half of a Korean-then-English
    /// pair. I did not re-measure it on a Korean Logic, so its provenance is "already trusted in
    /// shipped code", not "measured by me" — recorded here so nobody reads it as a fresh observation.
    ///
    /// **There is NO Japanese variant, and `save_as` therefore does not resolve on a Japanese Logic.**
    /// The File menu BAR has a measured `ファイル`, and an early draft of this change let that fact
    /// stand in for the item — "Japanese works without a third literal" — which it does not: the bar
    /// resolving is worthless if the item does not. The item's Japanese label has never been read off
    /// a live Japanese Logic, and this repository does not translate labels into a LabelSet. So the
    /// gap is recorded rather than papered over, and `Issue519SaveAsMenuLocaleTests` asserts the
    /// absence so it cannot quietly become an assumption.
    ///
    /// This is not a regression: the two hard-coded literals it replaces had exactly the same gap.
    ///
    /// The Korean label was corrected on 2026-09-03 after reading the File menu off a live Logic
    /// 12.3 running in Korean. The item is `별도 저장…`; the string carried here before,
    /// `다른 이름으로 저장…`, is in no menu of that build, so `save_as` refused every call with
    /// `element_not_found`. Byte-exact, in menu order:
    ///
    ///     저장                eca080ec9ea5
    ///     별도 저장…          ebb384eb8f8420eca080ec9ea5e280a6   <- this item
    ///     복사본 별도 저장…   ebb3b5ec82acebb3b820ebb384eb8f84…  <- Save a Copy As…
    ///     템플릿으로 저장…    ed859ced948ceba6bfec9cbceba19c20…  <- Save as Template…
    ///
    /// The neighbour `복사본 별도 저장…` CONTAINS this item's label, so the exact-match discipline
    /// is load-bearing: a prefix or contains match would save a copy instead. The unmeasured
    /// string is not kept as a second variant — nobody has seen it in any build, and an untested
    /// guess in a LabelSet is what this defect was.
    static let saveAsMenuItem = LabelSet(
        canonical: "Save As…",
        variants: ["별도 저장…", "別名で保存…", "Sichern unter …", "Guardar como…", "Enregistrer sous…", "Salva come…", "Salvar como…", "保存为…", "儲存為⋯"],
        rationale: "File menu entry that opens the Save panel; the panel is the only path to save_as. Japanese added 2026-09-07 by aligning the en-US and ja-JP navigation-free censuses of 2026-09-05 (#795): 1005 of 1031 rows align as matching blocks, and this label's element was read at File > Save As…. German read 2026-09-12 by aligning the en-US and de-DE navigation-free censuses of that day (#876): 1986 aligned pairs with 13 base and 2 target rows unplaced, and this label's string was read off a de-DE element whose AX role its own name requires."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://nibstrings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FKeyCommands.strings/en/300622.title#value"
    )

    /// #747: the Save panel's own window title, and the two "Organize my project as" radios inside
    /// it. Measured 2026-09-03 on a live Logic 12.3 in Korean by opening `파일 > 별도 저장…` and
    /// enumerating the panel: it is an `AXWindow` with subrole `AXDialog` titled `저장`, carrying
    /// exactly one filename field, one enabled save button, one cancel button, and two
    /// `AXRadioButton`s titled `패키지` and `폴더`.
    ///
    /// The classifier that recognises this panel compared all three against English literals, so on
    /// a Korean Logic it enumerated the right window and rejected it — `save_as` refused with
    /// `element_not_found` after the panel was already on screen.
    static let savePanelWindowTitle = LabelSet(
        canonical: "Save",
        variants: ["저장", "保存", "Sichern", "Guardar", "Enregistrer", "Salva", "Salvar", "儲存"],
        rationale: "Title of the Save As panel window; the structural classifier matches it exactly."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://nibstrings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FEXSKeyActions.strings/en/110.title#value"
    )

    /// #747: the `Package` radio in the Save panel. See `savePanelWindowTitle`.
    static let savePanelPackageRadio = LabelSet(
        canonical: "Package",
        variants: ["패키지", "パッケージ", "Paket", "Paquete", "Paquet", "Pacchetto", "Pacote", "包", "套件"],
        rationale: "One of the two project-organisation radios that identify the Save As panel."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://nibstrings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FSaveAsOptionsView.strings/en/Zb7-X8-NPE.title#value"
    )

    /// #747: the `Folder` radio in the Save panel. See `savePanelWindowTitle`.
    static let savePanelFolderRadio = LabelSet(
        canonical: "Folder",
        variants: ["폴더", "フォルダ", "Ordner", "Carpeta", "Dossier", "Cartella", "Pasta", "文件夹", "檔案夾"],
        rationale: "One of the two project-organisation radios that identify the Save As panel."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control, keyed `#mti` in Apple's own namespace; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Folder%23mti#value"
    )

    /// #519: File > Bounce.
    static let bounceMenuItem = LabelSet(
        canonical: "Bounce",
        variants: ["바운스", "バウンス", "Bouncen", "Renderizar", "并轨", "併軌", "Esegui il bounce"],
        rationale: "File menu entry that opens the Bounce dialog; menu-only in the AppleScript bounce path. Japanese added 2026-09-07 by aligning the en-US and ja-JP navigation-free censuses of 2026-09-05 (#795): 1005 of 1031 rows align as matching blocks, and this label's element was read at File > Bounce. German read 2026-09-12 by aligning the en-US and de-DE navigation-free censuses of that day (#876): 1986 aligned pairs with 13 base and 2 target rows unplaced, and this label's string was read off a de-DE element whose AX role its own name requires."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control, keyed `StrToolbItemName` in Apple's own namespace; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py."
            + " The Italian File submenu also uses Esegui il bounce, measured on the menu item itself.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/StrToolbItemName%7C%7C%7CBounce#value"
    )

    /// #519: the Bounce submenu's "Project or Section…" leaf. Both the curly-ellipsis (`…`) and
    /// literal three-dot (`...`) renderings have been observed across Logic builds, in both
    /// locales, so all four spellings are kept rather than assuming one glyph.
    static let projectOrSectionMenuItem = LabelSet(
        canonical: "Project or Section…",
        variants: ["프로젝트 또는 섹션…", "Project or Section...", "프로젝트 또는 섹션...", "プロジェクトまたは選択範囲…", "Projekt oder Abschnitt …", "Projekt oder Abschnitt …", "Proyecto o sección…", "Projet ou section…", "Progetto o sezione…", "Projeto ou Seção…", "项目或部分…", "計畫案或段落⋯"],
        rationale: "Bounce dialog's menu-driven entry point; multiple ellipsis renderings observed across Logic builds. Japanese added 2026-09-07 by aligning the en-US and ja-JP navigation-free censuses of 2026-09-05 (#795): 1005 of 1031 rows align as matching blocks, and this label's element was read at File > Bounce > Project or Section…. German read 2026-09-12 by aligning the en-US and de-DE navigation-free censuses of that day (#876): 1986 aligned pairs with 13 base and 2 target rows unplaced, and this label's string was read off a de-DE element whose AX role its own name requires."
            + " Extended on 2026-09-26 to every locale Logic ships by reading the row Apple keys this control keyed `Project or Section…`; the strings this label already carried are each one of that row's own values or a tolerance spelling kept beside them, so nothing measured was dropped and nothing was typed. The three-dot spellings stay as the readings they were. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Project%20or%20Section%E2%80%A6#value"
    )

    /// #519: File > Import.
    static let importMenuItem = LabelSet(
        canonical: "Import",
        variants: ["가져오기", "読み込む", "Importieren", "Importar", "Importer", "Importa", "导入", "輸入"],
        rationale: "File menu entry that opens the Import submenu used by midi.import_file. German read 2026-09-12 by aligning the en-US and de-DE navigation-free censuses of that day (#876): 1986 aligned pairs with 13 base and 2 target rows unplaced, and this label's string was read off a de-DE element whose AX role its own name requires."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control, keyed `#mti` in Apple's own namespace; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Import%23mti#value"
    )

    /// #519: File > Import > MIDI File….
    /// The title of Logic's MIDI-import open panel, used to tell that panel APART from the tempo
    /// alert that can follow an import.
    ///
    /// It was two literals in the AppleScript — `name is not "Import" and name is not "가져오기"` —
    /// and on a German Logic that test is TRUE of the import panel itself, so the still-open panel
    /// was taken for the tempo dialog and dismissed as one. `Importieren` was read off the product's
    /// own refusal on 2026-09-12 (#876), which reported `dialog_title: "Importieren"` while refusing
    /// `record_sequence` for a blocking dialog.
    ///
    /// This is still a NEGATIVE identification and that is the weaker half: it says which window is
    /// not the tempo alert rather than which one is. Positively identifying the tempo alert needs
    /// that alert measured on each locale, which has not been done.
    /// The button that commits Logic's MIDI-import open panel.
    ///
    /// German is DELIBERATELY ABSENT. The panel's own title was read off the product's refusal
    /// envelope; the button inside it was not, and a button label is not derivable from a window
    /// title — English spells both `Import`, and that coincidence is exactly what would make a
    /// guess look right until it silently clicked the wrong control. With no German variant the
    /// import fails to find its button and says so, which is the honest outcome until somebody
    /// opens that panel on a German Logic and reads it.
    static let midiImportCommitButton = LabelSet(
        canonical: "Import",
        variants: ["가져오기", "Importieren", "読み込む", "Importar", "Importer", "Importa", "导入", "輸入"],
        rationale: "The commit button of Logic's MIDI-import open panel. German read 2026-09-13 by OPENING the panel on a de-DE Logic and enumerating its buttons: `Abbrechen` and `Importieren`, the latter disabled until a file is chosen. It does share the panel's title — which is why it was held back until somebody looked rather than inferred from the window name."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control, keyed `#mti` in Apple's own namespace; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Import%23mti#value"
    )

    /// The button that DECLINES Logic's "import the tempo too?" alert after a MIDI import.
    ///
    /// Measured 2026-09-13 on a de-DE Logic by reading the alert (#876): it carries NO window name
    /// at all, its text is `Auch Tempo-Informationen importieren?`, and its buttons are `Nein`,
    /// `Tempo importieren` and `Abbrechen`. Declining is the only correct answer here — importing a
    /// file's tempo would rewrite the project's tempo map, which is a mutation the caller did not
    /// ask for and this operation cannot undo.
    ///
    /// `Abbrechen` is deliberately NOT a variant. Cancelling the alert is not the same as declining
    /// it, and a set that held both would let the wrong one be pressed first.
    static let midiImportDeclineTempoButton = LabelSet(
        canonical: "No",
        variants: ["아니요", "Nein", "いいえ", "Non", "Não", "否"],
        rationale: "Declines the post-import tempo alert so a MIDI import cannot rewrite the project's tempo map. German read 2026-09-13 off the live alert, whose buttons are `Nein` / `Tempo importieren` / `Abbrechen`."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/No#value"
    )

    /// The alert's own question text, which is how it can be identified POSITIVELY.
    ///
    /// The alert carries no window name, so the code that found it asked which AXDialog was *not*
    /// the import panel. That is a negative identification: on a German Logic it matched the import
    /// panel itself until the panel's title was measured, and it would match any other unnamed
    /// dialog Logic happens to raise. The question text is the thing that says this IS the tempo
    /// alert. Matched by containment because the rest of the alert is a paragraph of explanation.
    static let midiImportTempoAlertText = LabelSet(
        canonical: "tempo",
        variants: ["템포", "Tempo-Informationen", "テンポ", "Ritmo", "Andamento", "速度", "拍速"],
        rationale: "Positively identifies the post-import tempo alert, which exposes no window name. German text read 2026-09-13: `Auch Tempo-Informationen importieren?`. Callers match it by CONTAINMENT — the alert's body is a paragraph, and the question is one phrase inside it."
            + " Extended on 2026-09-26 to every locale Logic ships by reading the row Apple keys this control keyed `Tempo#mti` in Apple's own namespace; the strings this label already carried are each one of that row's own values or a tolerance spelling kept beside them, so nothing measured was dropped and nothing was typed. The row is the KEYWORD the containment consumer matches inside the alert's body, not the element's whole label: the alert is a paragraph and the tempo word is one phrase in it, so `Auch Tempo-Informationen importieren?` matches on `Tempo` and on the `Tempo-Informationen` reading kept beside it. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Tempo%23mti#value"
    )

    static let midiImportPanelTitle = LabelSet(
        canonical: "Import",
        variants: ["가져오기", "Importieren", "読み込む", "Importar", "Importer", "Importa", "导入", "輸入"],
        rationale: "Distinguishes Logic's MIDI-import open panel from the tempo alert that may follow it; both carry subrole AXDialog, so the title is the only separator available. German read 2026-09-12 from the product's own refusal envelope (#876), which named the blocking dialog `Importieren`."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control, keyed `#mti` in Apple's own namespace; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Import%23mti#value"
    )

    static let midiFileMenuItem = LabelSet(
        canonical: "MIDI File…",
        variants: ["MIDI 파일…", "MIDIファイル…", "MIDI-Datei …", "Archivo MIDI…", "Fichier MIDI…", "File MIDI…", "Arquivo de MIDI…", "MIDI 文件…", "MIDI 檔案⋯"],
        rationale: "Import submenu leaf that opens the MIDI file chooser for midi.import_file. German read 2026-09-12 by aligning the en-US and de-DE navigation-free censuses of that day (#876): 1986 aligned pairs with 13 base and 2 target rows unplaced, and this label's string was read off a de-DE element whose AX role its own name requires."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/MIDI%20File%E2%80%A6#value"
    )

    /// #519: Edit > Move.
    static let moveMenuItem = LabelSet(
        canonical: "Move",
        variants: ["이동", "Bewegen", "移動", "Trasladar", "Déplacer", "Sposta", "Mover", "移动"],
        rationale: "Edit menu entry that opens the Move submenu used to reposition a selected region. German read 2026-09-12 by aligning the en-US and de-DE navigation-free censuses of that day (#876): 1986 aligned pairs with 13 base and 2 target rows unplaced, and this label's string was read off a de-DE element whose AX role its own name requires."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Move#value"
    )

    /// #519: Edit > Move > To Playhead.
    static let toPlayheadMenuItem = LabelSet(
        canonical: "To Playhead",
        variants: ["재생헤드로", "Für Abspielposition", "再生ヘッド位置に", "Al cursor de reproducción", "Vers la tête de lecture", "Sulla testina di riproduzione", "Para o Cursor de Reprodução", "到播放头", "至播放磁頭"],
        rationale: "Move submenu leaf that repositions the selected region to the playhead. German read 2026-09-12 by aligning the en-US and de-DE navigation-free censuses of that day (#876): 1986 aligned pairs with 13 base and 2 target rows unplaced, and this label's string was read off a de-DE element whose AX role its own name requires."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/To%20Playhead#value"
    )

    /// Edit > Move > To Focused Track.
    static let toFocusedTrackMenuItem = LabelSet(
        canonical: "To Focused Track",
        variants: ["포커스된 트랙으로", "フォーカストラックへ", "Zur ausgewählten Spur", "A la pista activa", "Vers la piste active", "Sulla traccia in evidenza", "Para a Pista em Foco", "到聚焦轨道", "至焦點音軌"],
        rationale: "Edit > Move leaf that puts the selected region on the focused track. ko pressed on Logic 13.0 (7801), 2026-12-22 and 2026-12-23.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/To%20Focused%20Track#value"
    )

    /// #519: Navigate > Set Locators….
    /// `Navigate > Set Locators…`, in every language Logic ships, with and without the ellipsis.
    ///
    /// Two of the ten before this: `Set Locators…` and `로케이터 설정…`, both carrying U+2026, and
    /// the ellipsis is why the row was never found -- Apple ships `Set Locators` with no ellipsis
    /// in ten locales and ships NO row with one. It does ship ellipses elsewhere when a menu item
    /// opens a dialog (`Set Left Locator numerically…`, ko `숫자로 왼쪽 로케이터 설정…`), so their
    /// absence here is a fact about this string rather than about the resource format.
    ///
    /// That leaves a question nobody can answer without opening the Navigate menu, which is a
    /// recorded wedge risk on a live session: either the item really is `Set Locators` and the
    /// ellipsis this product has always carried is wrong, or macOS renders one the resource does
    /// not contain.
    ///
    /// The first version of this change answered it by carrying BOTH forms in all ten -- and the
    /// ratchet refused, correctly. Appending U+2026 to nine of Apple's values INVENTS nine
    /// strings: `Locator-Punkte setzen…` is not a value Logic ships, it is one this file made up,
    /// and `POLICY-LITERALS`'s list of literals answered nowhere may only shrink. So the ten
    /// derived values go in as they are, the two ellipsis forms that were already here stay
    /// because they are already on that list, and the eight languages whose menu might render an
    /// ellipsis stay open. Closing them needs somebody to read the menu, not somebody to type.
    ///
    /// The row is the TOOLBAR item's, `StrToolbItemName|||Set Locators`. The Navigate menu item
    /// has no row of its own in the corpus; `ActionBarCustomization.strings/100247.title` carries
    /// the same ten values, so the substitution changes no string and is named here rather than
    /// hidden.
    static let setLocatorsMenuItem = LabelSet(
        canonical: "Set Locators…",
        variants: ["Set Locators", "로케이터 설정", "ロケータを設定", "Locator-Punkte setzen", "Fijar localizadores", "Placer les locators", "Imposta localizzatori", "Definir Localizadores", "设定定位符", "設定定位點", "로케이터 설정…"],
        rationale: "Navigate > Set Locators, resolved by exact menu-item name. Derived from the row Apple keys the toolbar item under, carried beside the two ellipsis forms that predate this change; the other eight ellipsis renderings are NOT invented here, because appending one to a value Apple ships produces a string Apple does not. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/StrToolbItemName%7C%7C%7CSet%20Locators#value"
    )

    /// #519: Navigate > Go To. Korean Logic renders this the same `이동` string as Edit > Move
    /// (`moveMenuItem`) — the two LabelSets deliberately share that surface form under different
    /// English canonicals; each is scoped to its own menu bar by the caller's resolved parent
    /// specifier, so the shared Korean text never crosses into the wrong menu.
    static let goToMenuItem = LabelSet(
        canonical: "Go To",
        variants: ["이동", "移動", "Gehe zu", "Ir a", "Aller à", "Vai a", "Ir para", "前往"],
        rationale: "Navigate menu entry that opens the Go To submenu used by goto_position. German read 2026-09-12 by aligning the en-US and de-DE navigation-free censuses of that day (#876): 1986 aligned pairs with 13 base and 2 target rows unplaced, and this label's string was read off a de-DE element whose AX role its own name requires."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Go%20To#value"
    )

    /// #519: Navigate > Go To > Position….
    static let goToPositionMenuItem = LabelSet(
        canonical: "Position…",
        variants: ["위치…", "位置…", "Position …", "Posición…", "Posizione…", "Posição…", "位置⋯"],
        rationale: "Go To submenu leaf that opens the Go To Position dialog. German read 2026-09-12 by aligning the en-US and de-DE navigation-free censuses of that day (#876): 1986 aligned pairs with 13 base and 2 target rows unplaced, and this label's string was read off a de-DE element whose AX role its own name requires."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Position%E2%80%A6#value"
    )

    /// #519: Navigate > Open Marker List.
    static let openMarkerListMenuItem = LabelSet(
        canonical: "Open Marker List",
        variants: ["마커 목록 열기", "マーカーリストを開く", "Marker-Liste öffnen", "Abrir lista de marcadores", "Ouvrir la liste des marqueurs", "Apri elenco marcatori", "打开标记列表", "打開標記列表", "Abrir Lista de Marcadores"],
        rationale: "Navigate menu entry that opens the Marker List window. German read 2026-09-12 by aligning the en-US and de-DE navigation-free censuses of that day (#876): 1986 aligned pairs with 13 base and 2 target rows unplaced, and this label's string was read off a de-DE element whose AX role its own name requires."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Open%20Marker%20List#value"
    )

    /// Navigate > Open Marker Text.
    static let openMarkerTextMenuItem = LabelSet(
        canonical: "Open Marker Text",
        variants: ["마커 텍스트 열기", "マーカーテキストを開く", "Marker-Text öffnen", "Abrir texto de marcador",
                   "Ouvrir le texte des marqueurs", "Apri testo marcatore", "Abrir Texto do Marcador",
                   "打开标记文本", "打開標記文字"],
        rationale: "Navigate menu entry that opens the separate Marker Text window; pressed on Logic 13.0 in Korean on "
            + "2026-12-23. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Open%20Marker%20Text#value"
    )

    /// #519: Navigate > Create Marker.
    static let createMarkerMenuItem = LabelSet(
        canonical: "Create Marker",
        variants: ["마커 생성", "マーカーを作成", "Marker erzeugen", "Crear marcador", "Créer un marqueur", "Crea marcatore", "Criar Marcador", "创建标记", "製作標記"],
        rationale: "Navigate menu entry that creates a marker at the playhead. German read 2026-09-12 by aligning the en-US and de-DE navigation-free censuses of that day (#876): 1986 aligned pairs with 13 base and 2 target rows unplaced, and this label's string was read off a de-DE element whose AX role its own name requires."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control, keyed `StrToolbItemName` in Apple's own namespace; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/StrToolbItemName%7C%7C%7CCreate%20Marker#value"
    )

    /// Navigate > Rename Marker, which opens a text field on the marker under the playhead.
    static let renameMarkerMenuItem = LabelSet(
        canonical: "Rename Marker",
        variants: ["마커 이름 변경", "マーカーの名前を変更", "Marker umbenennen", "Renombrar marcador",
                   "Renommer le marqueur", "Rinomina marcatore", "Renomear Marcador", "给标记重新命名", "重新命名標記"],
        rationale: "Navigate menu entry that opens the name field; pressed on Logic 13.0 in Korean on 2026-12-23. "
            + "Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Rename%20Marker#value"
    )

    /// The mark of the playhead in a time ruler.
    static let playheadThumb = LabelSet(
        canonical: "Playhead thumb",
        variants: ["재생헤드 썸네일", "再生ヘッドのつまみ", "Symbol der Abspielposition", "Cuadro de cursor de reproducción",
                   "Barre de défilement de la tête de lecture", "Testina di riproduzione",
                   "Miniatura do cursor de reprodução", "播放头缩略图", "播放磁頭指標"],
        rationale: "AXDescription of the AXValueIndicator in the Tracks ruler; read on Logic 13.0 in Korean on "
            + "2026-12-23. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Playhead%20thumb#value"
    )

    /// Create MIDI Region in the shortcut menu of a software instrument track's lane.
    static let createMIDIRegionMenuItem = LabelSet(
        canonical: "Create MIDI Region",
        variants: ["MIDI 리전 생성", "MIDI リージョンを作成", "MIDI-Region erzeugen", "Crear pasaje MIDI",
                   "Créer une région MIDI", "Crea regione MIDI", "Criar Região de MIDI", "创建 MIDI 片段", "製作 MIDI 區段"],
        rationale: "Leaf of the lane's shortcut menu that makes an empty MIDI region (#1588). Checked offline by "
            + "Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Create%20MIDI%20Region#value"
    )

    /// The Marker List toolbar's own Edit menu button, not the application menu bar.
    /// The marker-list Edit TOGGLE, whose AXDescription is the whole phrase rather than the verb.
    ///
    /// Added 2026-09-16 (#892). `markerTextAreaToggle` compared against `edit marker` and
    /// `마커 편집` inline -- two of the ten languages Logic ships, so the toggle was unfindable in
    /// the other eight and the rename path had no way to say why. Every string here is a value
    /// Apple ships at the row named below; nothing was translated by hand.
    /// Track > New Software Instrument Track — the software-instrument leaf.
    ///
    /// Added 2026-09-16 (#892). `createTrackViaMenu` took `(korean:, english:)` and tried the
    /// Korean spelling first, so track creation worked in exactly two of the ten languages Logic
    /// ships and reported `Cannot find menu item` in the other eight. That is the report in #883.
    /// Every string here is a value Apple ships at the row below; the German carries a non-breaking
    /// space and the Traditional Chinese a U+22EF midline ellipsis, neither of which survives being
    /// typed.
    static let newSoftwareInstrumentTrackMenuItem = LabelSet(
        canonical: "New Software Instrument Track",
        variants: ["새로운 소프트웨어 악기 트랙", "新規ソフトウェア音源トラック", "Neue Spur für Software-Instrument", "Nueva pista de instrumento de software", "Nouvelle piste d’instrument logiciel", "Nuova traccia di strumento software", "Nova Pista de Instrumento de Software", "新建软件乐器轨道", "新增軟體樂器音軌"],
        rationale: "Track menu leaf for this track type, derived from the row Apple keys it under "
            + "so every language Logic ships is covered. Checked offline by "
            + "Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/New%20Software%20Instrument%20Track#value"
    )

    /// Track > New Audio Track — the audio leaf.
    ///
    /// Added 2026-09-16 (#892). `createTrackViaMenu` took `(korean:, english:)` and tried the
    /// Korean spelling first, so track creation worked in exactly two of the ten languages Logic
    /// ships and reported `Cannot find menu item` in the other eight. That is the report in #883.
    /// Every string here is a value Apple ships at the row below; the German carries a non-breaking
    /// space and the Traditional Chinese a U+22EF midline ellipsis, neither of which survives being
    /// typed.
    static let newAudioTrackMenuItem = LabelSet(
        canonical: "New Audio Track",
        variants: ["새로운 오디오 트랙", "新規オーディオトラック", "Neue Audiospur", "Nueva pista de audio", "Nouvelle piste audio", "Nuova traccia audio", "Nova Pista de Áudio", "新音频轨道", "新增音訊音軌"],
        rationale: "Track menu leaf for this track type, derived from the row Apple keys it under "
            + "so every language Logic ships is covered. Checked offline by "
            + "Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/New%20Audio%20Track#value"
    )

    /// Track > New Session Player SI Track… — the Session Player / Drummer leaf.
    ///
    /// Added 2026-09-16 (#892). `createTrackViaMenu` took `(korean:, english:)` and tried the
    /// Korean spelling first, so track creation worked in exactly two of the ten languages Logic
    /// ships and reported `Cannot find menu item` in the other eight. That is the report in #883.
    /// Every string here is a value Apple ships at the row below; the German carries a non-breaking
    /// space and the Traditional Chinese a U+22EF midline ellipsis, neither of which survives being
    /// typed.
    ///
    /// The German therefore appears TWICE, and the two differ only in two invisible characters. The
    /// first is Apple's row, with U+00A0 after `Session` and before `…`. The Track menu does not
    /// render it that way: its AXTitle on a German Logic 12.3 read 2026-09-26 has U+0020 in both
    /// places, and no `.strings` file in Logic's `de.lproj` carries that spelling. The menu match is
    /// exact, so with only the row the drummer create never found its item in German and fell
    /// through to a key command that created nothing (#883). The row stays, because it is what
    /// `derivedFrom` cites and what the offline check pins.
    static let newSessionPlayerTrackMenuItem = LabelSet(
        canonical: "New Session Player SI Track…",
        variants: ["새로운 Session Player SI 트랙…", "新規Session Playerソフトウェア音源トラック…", "Neue Session Player SI-Spur …", "Neue Session Player SI-Spur …", "Nueva pista SI de Session Player…", "Nouvelle piste SI Session Player…", "Nuova traccia SI Session Player…", "Nova Pista de IS de Session Player…", "新建伴奏乐手 SI 轨道…", "新增 Session Player SI 音軌⋯"],
        rationale: "Track menu leaf for this track type, derived from the row Apple keys it under "
            + "so every language Logic ships is covered. Checked offline by "
            + "Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/New%20Session%20Player%20SI%20Track%E2%80%A6#value"
    )

    /// Track > New External MIDI Track — the external MIDI leaf.
    ///
    /// Added 2026-09-16 (#892). `createTrackViaMenu` took `(korean:, english:)` and tried the
    /// Korean spelling first, so track creation worked in exactly two of the ten languages Logic
    /// ships and reported `Cannot find menu item` in the other eight. That is the report in #883.
    /// Every string here is a value Apple ships at the row below; the German carries a non-breaking
    /// space and the Traditional Chinese a U+22EF midline ellipsis, neither of which survives being
    /// typed.
    static let newExternalMIDITrackMenuItem = LabelSet(
        canonical: "New External MIDI Track",
        variants: ["새로운 외부 MIDI 트랙", "新規外部MIDIトラック", "Neue externe MIDI-Spur", "Nueva pista MIDI externa", "Nouvelle piste MIDI externe", "Nuova traccia MIDI esterno", "Nova Pista de MIDI Externa", "新外部 MIDI 轨道", "新增外部 MIDI 音軌"],
        rationale: "Track menu leaf for this track type, derived from the row Apple keys it under "
            + "so every language Logic ships is covered. Checked offline by "
            + "Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/New%20External%20MIDI%20Track#value"
    )

    /// Track > Rename Track, in every language Logic ships.
    ///
    /// Added 2026-09-16 (#892). The call site carried a three-element literal array -- English and
    /// two Korean spellings -- so the operation reached two of ten languages. `이름 변경` was
    /// carried beside the full phrase as a shorter Korean spelling; it is not one of this row's
    /// values and has been kept.
    static let renameTrackMenuItem = LabelSet(
        canonical: "Rename Track",
        variants: ["트랙 이름 변경", "トラック名を変更", "Spur umbenennen", "Renombrar pista", "Renommer la piste", "Rinomina traccia", "Renomear Pista", "给轨道重新命名", "重新命名音軌", "이름 변경"],
        rationale: "Track-menu leaf, derived from the row Apple keys it under so every language "
            + "Logic ships is covered. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Rename%20Track#value"
    )

    /// Track > Delete Track, in every language Logic ships.
    ///
    /// Added 2026-09-16 (#892). The call site carried a three-element literal array -- English,
    /// Korean and in one case Japanese -- so the operation reached three of ten languages. EXACT matching stays load-bearing: the same menu carries Delete Unused Tracks, whose
    /// Japanese ENDS WITH this one's, so containment would reach a different destructive command.
    static let deleteTrackMenuItem = LabelSet(
        canonical: "Delete Track",
        variants: ["트랙 삭제", "トラックを削除", "Spur löschen", "Eliminar pista", "Supprimer la piste", "Elimina traccia", "Apagar Pista", "删除轨道", "刪除音軌"],
        rationale: "Track-menu leaf, derived from the row Apple keys it under so every language "
            + "Logic ships is covered. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Delete%20Track#value"
    )

    /// Track > Create Track Stack…, in every language Logic ships (#1687). Opens the sheet that
    /// chooses a folder or summing stack. Read live on Logic 13.0 (7801) ko-KR 2026-12-08 as
    /// `Track Stack 생성…`. Apple's German row has U+00A0 before the ellipsis, but the Track menu
    /// draws U+0020 (`Spurstapel erzeugen …`, read live de-DE 2026-12-11); both are carried.
    static let createTrackStackMenuItem = LabelSet(
        canonical: "Create Track Stack…",
        variants: ["Track Stack 생성…", "Track Stackを作成…", "Spurstapel erzeugen\u{00A0}…", "Spurstapel erzeugen …", "Crear Track Stack…",
                   "Créer une Track Stack…", "Crea pila di tracce…", "Criar Track Stack…", "创建 Track Stack…", "製作音軌堆疊⋯"],
        rationale: "Track-menu leaf, derived from the row Apple keys it under so every language "
            + "Logic ships is covered. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Create%20Track%20Stack%E2%80%A6#value"
    )

    /// Track > Flatten Stack (#1687). Read live on Logic 13.0 (7801) ko-KR 2026-12-08 as `스택 평탄화`.
    /// The `#und` row (the Undo title) differs from this one in German and Spanish.
    static let flattenStackMenuItem = LabelSet(
        canonical: "Flatten Stack",
        variants: ["스택 평탄화", "スタックをフラット化", "Spurstapel reduzieren", "Compactar pila", "Aplatir la pile",
                   "Compatta pila", "Nivelar Stack", "展平堆栈", "壓平堆疊"],
        rationale: "Track-menu leaf, derived from the row Apple keys it under so every language "
            + "Logic ships is covered. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Flatten%20Stack#value"
    )

    /// The Folder radio button of the New Track Stack sheet (#1687), from the sheet's own nib row.
    /// Read live on Logic 13.0 (7801) ko-KR 2026-12-08 as `폴더 스택` (AXRadioButton title).
    static let folderStackRadio = LabelSet(
        canonical: "Folder stack",
        variants: ["Folder Stack", "폴더 스택", "フォルダスタック", "Ordnerstapel", "Pila de carpetas", "Pile de dossiers",
                   "Pila cartella", "Conjunto de pastas", "文件夹堆栈", "檔案夾堆疊"],
        rationale: "New Track Stack sheet radio button, derived from the row Apple keys it under so every language "
            + "Logic ships is covered. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://nibstrings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FNewTrackStack.strings/en/300305.title#value",
        alsoDerivedFrom: ["logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FNewTrackStack.strings/ko/300305.title#value"]
    )

    /// The Summing radio button of the New Track Stack sheet (#1687), from the sheet's own nib row.
    /// Read live on Logic 13.0 (7801) ko-KR 2026-12-08 as `서밍 스택`. Japanese is `サミングスタック`
    /// here; the Localizable row `Summing Stack` says `サミングトラック`, so the nib row is used.
    static let summingStackRadio = LabelSet(
        canonical: "Summing stack",
        variants: ["Summing Stack", "서밍 스택", "サミングスタック", "Summenstapel", "Pila de suma", "Pile de sommation",
                   "Pila somma", "Conjunto de soma", "总和堆栈", "匯合堆疊"],
        rationale: "New Track Stack sheet radio button, derived from the row Apple keys it under so every language "
            + "Logic ships is covered. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://nibstrings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FNewTrackStack.strings/en/300304.title#value",
        alsoDerivedFrom: ["logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FNewTrackStack.strings/ko/300304.title#value"]
    )

    /// The Mixer strip switch that opens and closes a track stack (#1687), by AXDescription. Read
    /// live on Logic 13.0 (7801) ko-KR 2026-12-08: `Track Stack`. de-DE draws `Spurstapel`
    /// (read live 2026-12-11), which is the value of MAMixer's lowercase `track stack` row, not of
    /// `Track Stack`; both rows are carried (matching is case-insensitive).
    static let mixerTrackStackSwitch = LabelSet(
        canonical: "Track Stack",
        variants: ["Pila di tracce", "音軌堆疊", "Spurstapel"],
        rationale: "Mixer strip AXSwitch description, derived from the row Apple keys it under so every language "
            + "Logic ships is covered. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Track%20Stack#value",
        alsoDerivedFrom: ["logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/track%20stack#value"]
    )

    /// The Marker Text window's own switch: on, the window follows the playhead from marker to marker.
    static let catchPlayheadToggle = LabelSet(
        canonical: "Catch Playhead",
        variants: ["재생헤드 캐치", "再生ヘッドをキャッチします", "Abspielposition folgen", "Seguir cursor al reproducir",
                   "Capturer la tête de lecture", "Segui testina di riproduzione",
                   "Seguir o cursor de reprodução", "跟随播放头", "抓取播放磁頭"],
        rationale: "The Marker Text window's Catch checkbox, read by AXDescription; `재생헤드 캐치` was read there on "
            + "Logic 13.0 on 2026-12-23. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Catch%20Playhead#value"
    )

    static let markerListEditMenuButton = LabelSet(
        canonical: "Edit",
        variants: ["編集", "편집", "Bearbeiten", "Edición", "Édition", "Modifica", "Editar", "编辑", "編輯"],
        rationale: "Live-confirmed on Logic 12.3: the Marker List toolbar AXMenuButton exposes the exact AXDescription `編集` in Japanese and `편집` in Korean; the bottom AXButton with the same label is deliberately rejected unless its actions advertise AXShowMenu. German read 2026-09-12 by aligning the en-US and de-DE navigation-free censuses of that day (#876): 1986 aligned pairs with 13 base and 2 target rows unplaced, and this label's string was read off a de-DE element whose AX role its own name requires."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control, keyed `#mti` in Apple's own namespace; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Edit%23mti#value"
    )

    /// The Marker List's own "Number of Items" static text — Logic's independent rendering of
    /// the marker count, used as a second witness alongside the table's row projections. Matched
    /// against both AXDescription and AXHelp, mirroring the Event List reader's
    /// `readStaticText(help:)` precedent for the same node.
    ///
    /// All three forms are read off a live Logic 12.3, never translated: the app was switched with
    /// `defaults write com.apple.logic10 AppleLanguages`, restarted, and the node's AXDescription
    /// read directly. Both localized forms answer the SAME string on AXDescription and AXHelp, and
    /// the Korean one carries a space (`항목 수`) while the Japanese one does not (`項目数`) — which
    /// is why they are pinned as measured strings and not derived from one another.
    static let markerListNumberOfItemsLabel = LabelSet(
        canonical: "Number of Items",
        variants: ["항목 수", "項目数", "Anzahl der Objekte", "Número de ítems", "Nombre d’éléments", "Numero di elementi", "Número de Itens", "项目数", "項目數量"],
        rationale: "Live-measured on Logic 12.3 on 2026-08-17: AXDescription and AXHelp both read `항목 수` in Korean and `項目数` in Japanese, alongside the English `Number of Items`. Until that date this LabelSet deliberately carried no variants because none had been measured; the values it renders were measured in the same pass (`2개의 마커`, `0個のマーカー`) and drove the count parser's separator rule."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Number%20of%20Items#value"
    )

    /// The destructive Marker List Edit-menu command. This must always be whole-string matched.
    static let markerListDeleteMenuItem = LabelSet(
        canonical: "Delete",
        variants: ["削除", "삭제", "Löschen", "Suprimir", "Supprimer", "Elimina", "刪除", "Eliminar", "Apagar", "删除"],
        rationale: "Live-confirmed on Logic 12.3: Marker List Delete is `削除` in Japanese and `삭제` in Korean. It is used only with exactStrict because the Edit menu also has Delete-Undo-History entries; prefix or containment matching can reach a different destructive command."
            + " The menu item is the row `Delete`. `Delete#key` is the key on the keyboard, which Logic leaves in English in Simplified Chinese and Portuguese: deleting a marker was refused there (zh-CN, 2026-12-25)."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control, keyed `#key` in Apple's own namespace; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Delete#value",
        alsoDerivedFrom: ["logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Delete%23key#value"]
    )

    static let undoMenuItemPrefix = LabelSet(
        canonical: "Undo %@",
        variants: ["%@ 실행 취소", "取り消す- %@", "„%@“ widerrufen", "Deshacer %@", "Annuler %@", "Annulla %@", "Desfazer %@", "撤销%@", "還原「%@」"],
        rationale: "The Edit menu's Undo entry is a title TEMPLATE, not a prefix: Apple ships `Undo %@`, and ko `%@ 실행 취소`, de `„%@“ widerrufen` and zh_TW `還原「%@」` put the `%@` first or inside quotes (read from Apple's data 2026-09-28; no Logic has been read showing our insert's entry outside English)."
            + " Each string is the row's own value in that locale, copied by script from the row named below, so nothing here is typed; English is the canonical. The earlier variant `실행 취소` is NOT kept: it is not a value of the row, and as a prefix it matched nothing Korean Logic offers except `실행 취소할 수 없음`, the can't-undo entry."
            + " Read only in the template match mode, through `editUndoMenuPath`; both fixed parts must match and the operation between them be non-empty. fr `Annuler` and it `Annulla` alone equal the Cancel word (~105 rows each in Apple's data) and es `Deshacer` equals Revert, which is why the old prefix reading was not safe on its own. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Undo%20%25%40#value"
    )

    /// A region's description while its track is muted: the name, then Logic's own words.
    static let mutedRegionDescription = LabelSet(
        canonical: "%@, muted",
        variants: ["%@, 음소거", "%@、ミュート中", "%@, stummgeschaltet", "%@, silenciado", "%@, son désactivé", "%@, muta", "%@，已静音", "%@，已靜音"],
        rationale: "Muting a track adds these words to the description of its regions, on the same AX element (measured 2026-12-25 on Logic 13.0, en-US: `MIDI 리전` became `MIDI 리전, muted`). They are a state and not part of the name."
            + " Each string is the row's own value in that locale, copied by script from the row named below; es and pt share one. Read only through regionNameWithoutMute. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/%25%40%2C%20muted#value"
    )

    /// Every such ending is dropped: a region that is itself named "Pad, muted" gets a second one. Two regions
    /// that differ only here come out equal, and the callers refuse a name that is not unique at its place.
    static func regionNameWithoutMute(_ description: String) -> String {
        #if DEBUG
        LanguageTrace.parses("regionNameWithoutMute", description)
        #endif
        let words = mutedRegionDescription.labels.compactMap { $0.components(separatedBy: "%@").last }
        var name = description
        while let tail = words.first(where: { name.hasSuffix($0) && name.count > $0.count }) { name.removeLast(tail.count) }
        return name
    }

    /// What the Edit-menu Undo entry says when the thing on top of the stack is a plug-in insert.
    ///
    /// The rollback path matched only the "Undo" prefix, so it pressed whatever was on top. Measured
    /// on Logic 12.3 the entry for our own insert reads "Undo Insert Plug-in in Channel Strip", and
    /// the same menu offers unrelated entries such as "Undo selected Channel Strips" — pressing one
    /// of those undoes the user's work instead of ours.
    static let undoPluginInsertMenuItem = LabelSet(
        canonical: "Insert Plug-in in Channel Strip",
        variants: ["채널 스트립에 플러그인 삽입", "채널 스트립의 플러그인 삽입", "チャンネルストリップにプラグインを挿入", "Plug-in in Channel-Strip einfügen", "inserción del módulo del canal", "Insérer le module dans la tranche de console", "Inserisci plugin nella channel strip", "Inserir Plug-in no Canal", "在通道条中插入插件", "在聲道控制排中插入外掛模組"],
        rationale: "Confirms the Undo entry describes OUR insert before a rollback presses it."
            + " Extended on 2026-09-26 to every locale Logic ships by reading the row Apple keys this control keyed `Insert Plug-in in Channel Strip#und` in Apple's own undo namespace; the strings this label already carried are each one of that row's own values or a tolerance spelling kept beside them, so nothing measured was dropped and nothing was typed. The row is the undo-operation NAME the containment consumer in AccessibilityChannel+VerifiedPlugins matches inside the Edit menu's Undo title, not the element's whole label: Logic offers `Undo Insert Plug-in in Channel Strip`, and the operation is the part after `Undo`. The Korean reading `채널 스트립에 플러그인 삽입` stays beside Apple's `채널 스트립의 플러그인 삽입`. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Insert%20Plug-in%20in%20Channel%20Strip%23und#value"
    )

    static let goToPositionDialogTitle = LabelSet(
        canonical: "Go To Position",
        variants: ["위치로 이동", "位置の移動", "Zu Position", "Ir a la posición", "Aller à la position", "Vai a posizione", "Ir para a posição", "前往位置"],
        rationale: "Used only to dismiss a stale dialog before another verified operation. This covers the reviewed EN/KO/JA dialog titles; broader locale/menu policy remains tracked separately. German read 2026-09-12 by OPENING the dialog on a de-DE Logic and reading its window title (#876), twice, both times `Zu Position` on an AXFloatingWindow. It is not in the navigation-free census — the census opens nothing — which is why the live run that needed it reported `dialog_unidentified_new_window`: the menu leaf fired, the window appeared, and the product could not name it. The AppleScript literal list this LabelSet now renders also carried `Go to Position`, and it is NOT carried here. It had no provenance, `matches(_:mode:.exactStrict)` is case-sensitive so the Swift side never accepted it either, and keeping it would put two members in this set that differ only by case — which `check-probe-product-drift.py` refuses, because a later move to case-folded matching would merge them. So the generated handler is deliberately NARROWER than the literal it replaced by exactly that one string, and the two sides now agree."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://nibstrings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FGotoPosition.strings/en/5.title#value"
    )

    static let keyCommandsWindowTitle = LabelSet(
        canonical: "Key Command Assignments",
        variants: [
            "키 명령 할당",
            "キーコマンドの割り当て", "Tastaturkurzbefehlzuweisungen",
            "Asignaciones de comandos de teclado", "Assignations de raccourcis clavier",
            "Assegnazioni comandi da tastiera", "Atribuições de Comandos de Teclado",
            "键盘命令分配", "按鍵指令指定"
        ],
        rationale: "Identifies the Key Commands window by title substring. The window Logic opened for"
            + " Option+K was titled `키 명령 할당 – U.S. – 편집됨` when it was read live 2026-09-14 and"
            + " `Assegnazioni comandi da tastiera – U.S. – Modificato` on an Italian Logic 2026-09-28;"
            + " only the head is matched because the preset name and the edited marker vary. Apple's"
            + " row is Localizable `Key Command Assignments`, and KeyCommands `5.title` (the nib's own"
            + " title) carries the same values, differing only by case in pt. Until #1028 P1b the"
            + " set held ControllerAssignments `2163.title` (`Key Command`, `Comando da tastiera`):"
            + " a row the ten-locale derivation check passed and the window does not show. Its"
            + " German, Spanish, French, Italian and Portuguese values are not substrings of this"
            + " title, so the setup reported that the window had not opened when it had.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Key%20Command%20Assignments#value",
        alsoDerivedFrom: ["logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FKeyCommands.strings/ko/5.title#value"]
    )

    static let recordArmKeyCommandName = LabelSet(
        canonical: "Toggle Track Record Enable",
        variants: ["트랙 녹음 활성화 토글", "トラックの録音可能を切り替え", "トラックの録音可能を切り替える",
                   "Spur für die Aufnahme aktivieren ein-/aus",
                   "Spur für die Aufnahme aktivieren ein-/ausschalten",
                   "Activar/desactivar grabación de pista",
                   "Activer/Désactiver l’enregistrement sur piste", "开关轨道录音启用",
                   "Attiva/disattiva abilitazione registrazione traccia",
                   "Ativar/Desativar Gravação das Pistas", "切換音軌錄音啟用"],
        rationale: "The Key Commands entry `system.setup_arm_key` assigns a chord to. Apple names it"
            + " twice: `Localizable.strings` keys the command by its English name, and QuickHelp"
            + " titles it `KCE_390_ToggTrackRec`. The Key Commands list reads the first: the ko"
            + " search read live 2026-09-14 returned `채널 스트립 녹음 활성화 토글` and"
            + " `퍼포먼스 녹음 활성화 켬/끔` beside this command, and both are values of that file and"
            + " of no QuickHelp title. QuickHelp is English in Italian, Portuguese and Traditional"
            + " Chinese (the file is byte-identical to English, #1028); `Localizable.strings` is"
            + " translated in all ten, so it is the row the typed query derives from (#1028 P1b)."
            + " The two rows differ in German (`ein-/aus` against `ein-/ausschalten`) and Japanese"
            + " (`切り替え` against `切り替える`); both spellings are members so a reading of either"
            + " matches. Apple's French QuickHelp value carries a trailing no-break space; `.exact`"
            + " trims surrounding whitespace, so it is stored without one.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Toggle%20Track%20Record%20Enable#value",
        alsoDerivedFrom: ["logic-canon://quickhelp/QuickHelp/en/KCE_390_ToggTrackRec#Title"]
    )

    // MARK: Chord Track (#1588)

    static let chordTrackGlobalTracksMenuItem = LabelSet(
        canonical: "Global Tracks",
        variants: ["글로벌 트랙", "グローバルトラック", "Globale Spuren", "Pistas globales", "Pistes globales", "Tracce globali", "Pistas Globais", "全局轨道", "通用音軌"],
        rationale: "Track > Global Tracks submenu title that holds the Chord Track toggle (#1588). ko read 2026-12-15 on Logic 13.0 (7801). Values are Apple's row in all ten locales.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Global%20Tracks#value"
    )

    static let chordTrackMenuItem = LabelSet(
        canonical: "Chord Track",
        variants: ["코드 트랙", "コードトラック", "Akkordspur", "Pista de acordes", "Piste d’accords", "Traccia Accordo", "Pista de Acordes", "和弦轨道", "和弦音軌"],
        rationale: "Track > Global Tracks > Chord Track menu item; its AXMenuItemMarkChar says whether the Chord Track is shown (#1588). ko read 2026-12-15 on Logic 13.0 (7801). Values are Apple's row in all ten locales.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Chord%20Track#value"
    )

    /// Track > Global Tracks > Show Chord Track, the title Logic gives the item once its menu was refreshed.
    /// Until then the same item is called `Chord Track` (`chordTrackMenuItem`), and it can keep an old verb, so
    /// the lane says whether the track is shown, not the title. Composed from `Show %@` and `Chord Track`.
    static let showChordTrackMenuItem = LabelSet(
        canonical: "Show Chord Track",
        variants: ["코드 트랙 보기", "コードトラックを表示", "Akkordspur einblenden", "Mostrar Pista de acordes", "Afficher Piste d’accords", "Mostra Traccia Accordo", "Mostrar Pista de Acordes", "显示和弦轨道", "顯示「和弦音軌」"],
        rationale: "Composed from Apple's `Show %@` template and the Chord Track noun. ko `코드 트랙 보기` read in the "
            + "Global Tracks submenu of Logic 13.0 (7801) on 2026-12-23."
    )

    /// Track > Global Tracks > Hide Chord Track, the title Logic gives the item once its menu was refreshed.
    /// Until then the same item is called `Chord Track` (`chordTrackMenuItem`), and it can keep an old verb, so
    /// the lane says whether the track is shown, not the title. Composed from `Hide %@` and `Chord Track`.
    /// logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Hide%20%25%40#value
    /// en: "Hide %@"
    static let hideChordTrackMenuItem = LabelSet(
        canonical: "Hide Chord Track",
        variants: ["코드 트랙 가리기", "コードトラックを非表示", "Akkordspur ausblenden", "Ocultar Pista de acordes", "Masquer Piste d’accords", "Nascondi Traccia Accordo", "Ocultar Pista de Acordes", "隐藏和弦轨道", "隱藏「和弦音軌」"],
        rationale: "Composed from Apple's `Hide %@` template and the Chord Track noun. ko `코드 트랙 보기` read in the "
            + "Global Tracks submenu of Logic 13.0 (7801) on 2026-12-23."
    )

    static let chordTrackLane = LabelSet(
        canonical: "Chord Track",
        variants: ["코드 트랙", "コードトラック", "Akkordspur", "Pista de acordes", "Piste d’accords", "traccia Accordo", "Pista de Acordes", "和弦轨道", "和弦音軌"],
        rationale: "AXDescription of the Chord Track lane (AXLayoutArea) that holds the chord groups (#1588). ko read 2026-12-15 on Logic 13.0 (7801). Values are Apple's row in all ten locales.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Chord%20Track%23acc#value"
    )

    static let chordTrackCreateChordButton = LabelSet(
        canonical: "Create Chord",
        variants: ["코드 생성", "コードを作成", "Akkord erstellen", "Crear acorde", "Créer un accord", "Crea accordo", "Criar Acorde", "创建和弦", "製作和弦"],
        rationale: "Chord Track header button that inserts a chord group at the playhead (#1588). ko read 2026-12-15 on Logic 13.0 (7801). Values are Apple's row in all ten locales.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Create%20Chord#value"
    )

    static let chordTrackChordContainer = LabelSet(
        canonical: "chord container",
        variants: ["코드 컨테이너", "コードコンテナ", "Akkordcontainer", "contenedor de acordes", "conteneur d’accords", "contenitore accordi", "contêiner de acordes", "和弦容器"],
        rationale: "AXDescription of the AXLayoutArea inside a chord group that holds its chord items (#1588). ko read 2026-12-15 on Logic 13.0 (7801). Values are Apple's row in all ten locales.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/chord%20container#value"
    )

    static let chordTrackNoChordMenuItem = LabelSet(
        canonical: "No Chord",
        variants: ["코드 없음", "コードなし", "Kein Akkord", "Sin acorde", "Aucun accord", "Nessun accordo", "Sem Acorde", "无和弦", "沒有和弦"],
        rationale: "Last item of the chord editor's root-note menu; witnesses that the open menu is the root menu (#1588). ko read 2026-12-15 on Logic 13.0 (7801). Values are Apple's row in all ten locales.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/No%20Chord#value"
    )

    static let chordTrackChordGroupFormat = LabelSet(
        canonical: "chord group %@",
        variants: ["코드 그룹 %@", "コードグループ %@", "Akkordgruppe %@", "grupo de acordes %@", "groupe d’accords %@", "gruppo di accordi %@", "和弦组“%@”", "和弦群組 %@"],
        rationale: "Template of a chord group's AXDescription; `%@` is the chord name Logic reads back, e.g. `코드 그룹 d major/f sharp` (#1588). ko read 2026-12-15 on Logic 13.0 (7801). Values are Apple's row in all ten locales.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/chord%20group%20%25%40#value"
    )

    /// ChordsKit Localizable.strings (Logic 13): es/it/fr use fixed Do with the same accidental suffix.
    static func chordNoteSymbol(_ title: String) -> String {
        #if DEBUG
        LanguageTrace.parses("chordNoteSymbol", title)
        #endif
        let suffix = title.hasSuffix("♯") || title.hasSuffix("♭") ? String(title.suffix(1)) : ""
        switch title.dropLast(suffix.count) {
        case "Do": return "C" + suffix
        case "Re", "Ré": return "D" + suffix
        case "Mi": return "E" + suffix
        case "Fa": return "F" + suffix
        case "Sol": return "G" + suffix
        case "La": return "A" + suffix
        case "Si": return "B" + suffix
        default: return title
        }
    }

    static let chordEditorRootNote = LabelSet(
        canonical: "Root Note",
        variants: ["근음", "ルートノート", "Grundton", "Tónica", "Note fondamentale", "Nota fondamentale", "Fundamental", "根音符", "根音"],
        rationale: "Head of the chord editor's root-note button description, `<label>, <note>` (#1588). ko read 2026-12-15 on Logic 13.0 (7801). Values are Apple's row in all ten locales.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAApplication.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Root%20Note#value"
    )

    static let chordEditorBassNote = LabelSet(
        canonical: "Bass Note",
        variants: ["베이스 음", "ベースノート", "Bassnote", "Nota grave", "Note de basse", "Nota basso", "Baixo", "低音音符", "貝斯音符"],
        rationale: "Head of the chord editor's bass-note button description, `<label>, <note>` (#1588). ko read 2026-12-15 on Logic 13.0 (7801). Values are Apple's row in all ten locales.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAApplication.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Bass%20Note#value"
    )

    static let chordEditorBassNone = LabelSet(
        canonical: "None",
        variants: ["없음", "なし", "Keine", "Ninguno", "Non", "Nessuno", "Nenhum", "无", "無"],
        rationale: "First item of the chord editor's bass-note menu, no bass note; witnesses that the open menu is the bass menu (#1588). ko read 2026-12-15 on Logic 13.0 (7801). Values are Apple's row in all ten locales.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAApplication.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/None#value"
    )

    static let chordEditorChordTypes = LabelSet(
        canonical: "Chord Types",
        variants: ["코드 유형", "コードタイプ", "Akkordtypen", "Tipos de acorde", "Types d’accord", "Tipi di accordi", "和弦类型", "和弦類型"],
        rationale: "AXDescription of the chord editor's chord-type toggle grid (#1588). ko read 2026-12-15 on Logic 13.0 (7801). Values are Apple's row in all ten locales.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAApplication.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Chord%20Types#value"
    )

    static let chordEditorExtensions = LabelSet(
        canonical: "Extensions",
        variants: ["확장", "テンション", "Erweiterungen", "Extensiones", "Estensioni", "Extensões", "延伸", "延伸功能"],
        rationale: "AXDescription of the chord editor's extension toggle grid (#1588). ko read 2026-12-15 on Logic 13.0 (7801). Values are Apple's row in all ten locales.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAApplication.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Extensions#value"
    )

    static let chordQualityMajor = LabelSet(
        canonical: "Major",
        variants: ["메이저", "メジャー", "Dur", "Mayor", "Majeure", "Maggiore", "Maior", "大调", "大調"],
        rationale: "Chord editor chord-type toggle; Logic appends a trailing space to the description (#1588). ko read 2026-12-15 on Logic 13.0 (7801). Values are Apple's row in all ten locales.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAApplication.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Major#value"
    )

    static let chordQualityMinor = LabelSet(
        canonical: "Minor",
        variants: ["마이너", "マイナー", "Moll", "Menor", "Mineure", "Minore", "小调", "小調"],
        rationale: "Chord editor chord-type toggle; Logic appends a trailing space to the description (#1588). ko read 2026-12-15 on Logic 13.0 (7801). Values are Apple's row in all ten locales.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAApplication.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Minor#value"
    )

    static let chordQualitySus2 = LabelSet(
        canonical: "Sus 2",
        variants: ["서스테인 2", "Vorhalt 2", "Sos 2", "sus2", "延音 2"],
        rationale: "Chord editor chord-type toggle; Logic appends a trailing space to the description (#1588). ko read 2026-12-15 on Logic 13.0 (7801). Values are Apple's row in all ten locales.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAApplication.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Sus%202#value"
    )

    static let chordQualitySus4 = LabelSet(
        canonical: "Sus 4",
        variants: ["서스테인 4", "Vorhalt 4", "Sos 4", "sus4", "延音 4"],
        rationale: "Chord editor chord-type toggle; Logic appends a trailing space to the description (#1588). ko read 2026-12-15 on Logic 13.0 (7801). Values are Apple's row in all ten locales.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAApplication.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Sus%204#value"
    )

    static let chordQualityAugmented = LabelSet(
        canonical: "Augmented",
        variants: ["증", "オーギュメント", "Übermäßig", "Aumentado", "Augmenté", "Aumentato", "增", "擴增"],
        rationale: "Chord editor chord-type toggle; Logic appends a trailing space to the description (#1588). ko read 2026-12-15 on Logic 13.0 (7801). Values are Apple's row in all ten locales.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAApplication.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Augmented#value"
    )

    static let chordQualityDiminished = LabelSet(
        canonical: "Diminished",
        variants: ["감", "ディミニッシュ", "Vermindert", "Disminuido", "Diminué", "Diminuita", "Diminuto", "减", "減少"],
        rationale: "Chord editor chord-type toggle; Logic appends a trailing space to the description (#1588). ko read 2026-12-15 on Logic 13.0 (7801). Values are Apple's row in all ten locales.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAApplication.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Diminished#value"
    )

    static let chordExtensionMajor7 = LabelSet(
        canonical: "major 7",
        variants: ["메이저 7", "メジャー7", "Dur 7", "mayor 7", "majeure 7", "settima maggiore", "7ª maior", "大调 7", "大調 7"],
        rationale: "Chord editor extension toggle, the only extension whose label is a word rather than a symbol (#1588). ko read 2026-12-15 on Logic 13.0 (7801). Values are Apple's row in all ten locales.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAApplication.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/major%207#value"
    )

    static let midiCommandRegionLoop = LabelSet(
        canonical: "Loop Regions/Cells/Folders On/Off",
        variants: ["루프 리전/셀/폴더 켬/끔", "リージョン/セル/フォルダをループ　オン/オフ", "„Loop für Regionen/Zellen/Ordner“ ein/aus", "Activar/desactivar loop de pasajes/celdas/carpetas", "Régions/Cellules/Dossiers de boucle activés/désactivés", "Attiva/disattiva loop regioni/celle/cartelle", "Ativar/Desativar Loop de Regiões/Células/Pastas", "循环片段/单元格/文件夹开/关", "開啟/關閉循環區段/輸入格/檔案夾"],
        rationale: "Localized search text for the fixed MIDI Key Commands check. A matching label cannot identify the source port.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Loop%20Regions%2FCells%2FFolders%20On%2FOff#value"
    )

    static let midiCommandRegionStart = LabelSet(
        canonical: "Set Region/Event/Marquee Start to Playhead Position",
        variants: ["리전/이벤트/마키 시작점을 재생헤드 위치로 설정", "リージョン/イベント/マーキーの開始位置を再生ヘッドの位置に設定", "Region/Event/Marquee-Start auf Abspielposition setzen", "Establecer el inicio de pasaje/evento/marquesina en la posición del cursor de reproducción", "Régler le début de la région/l’évènement/la sélection sur la tête de lecture", "Imposta inizio regione/evento/selezione a cornice sulla posizione della testina di riproduzione", "Definir Início da Região/Evento/Marquee na Posição do Cursor de Reprodução", "将片段/事件/选取框开头设定到播放头位置", "將區段/事件/跑馬燈起點設為播放磁頭位置"],
        rationale: "Localized search text for the fixed MIDI Key Commands check. A matching label cannot identify the source port.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Set%20Region%2FEvent%2FMarquee%20Start%20to%20Playhead%20Position#value"
    )

    static let midiCommandRegionEnd = LabelSet(
        canonical: "Set Region/Event/Marquee End to Playhead Position",
        variants: ["리전/이벤트/마키 끝점을 재생헤드 위치로 설정", "リージョン/イベント/マーキーの終了位置を再生ヘッドの位置に設定", "Region/Event/Marquee-Ende auf Abspielposition setzen", "Establecer el final de pasaje/evento/marquesina en la posición del cursor de reproducción", "Régler la fin de la région/l’évènement/la sélection sur la tête de lecture", "Imposta fine regione/evento/selezione a cornice sulla posizione della testina di riproduzione", "Definir Fim da Região/Evento/Marquee na Posição do Cursor de Reprodução", "将片段/事件/选取框末端设定到播放头位置", "將區段/事件/跑馬燈結尾設為播放磁頭位置"],
        rationale: "Localized search text for the fixed MIDI Key Commands check. A matching label cannot identify the source port.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Set%20Region%2FEvent%2FMarquee%20End%20to%20Playhead%20Position#value"
    )

    static let midiCommandBounceInPlace = LabelSet(
        canonical: "Bounce Regions/Cells in Place",
        variants: ["리전/셀 바운스 후 대치", "リージョン/セルを所定の場所にバウンス", "Regionen/Zellen an gleicher Stelle bouncen", "Bounce de pasajes/celdas in situ", "Bounce des régions/cellules à leur place", "Esegui il bounce delle regioni/celle in posizione", "Renderiza as regiões/células in loco", "原位并轨片段/单元格", "在原處與區段/輸入格併軌", "Bounce Regions/Cells in Place…", "리전/셀 바운스 후 대치…", "Regionen/Zellen an gleicher Stelle bouncen …"],
        rationale: "Localized search text and measured dialog rows for Bounce in Place. A matching label cannot identify the source port.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/StrToolbTooltip%7C%7C%7CBounce%20Regions%2FCells%20in%20Place#value"
    )

    /// The catalog's existing English Key Commands name is reproduced by substituting the localized
    /// `Metronome Click` noun into Logic's localized `Toggle %@` template. The composed title is not
    /// a standalone row in the shipped tables, so it deliberately has no `derivedFrom` citation.
    /// These are exact bundle-derived candidates; native UI qualification remains separate. All ten values were
    /// produced by `Scripts/derive_label_variants.py --compose "Toggle %@" "Metronome Click"`
    /// against the preserved Logic 12.3 build 6674 bundle on 2026-11-08.
    /// value: Toggle %@
    /// logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Toggle%20%25%40#value
    /// value: Metronome Click
    /// logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Metronome%20Click#value
    static let metronomeClickKeyCommandName = LabelSet(
        canonical: "Toggle Metronome Click",
        variants: ["토글 메트로놈 클릭", "メトロノームクリックを切り替え", "Metronom-Klick ein/aus",
                   "Activar/desactivar Sonido del metrónomo", "Activer/Désactiver Clic du métronome",
                   "Attiva/disattiva Clic metronomo", "Alternar Clique do metrônomo",
                   "开关节拍器咔嗒声", "切換 節拍器卡嗒聲"],
        rationale: "Provides exact bundle-derived candidates for the transport.toggle_metronome Key Commands row; native UI qualification remains separate."
            + " Every"
            + " member is a mechanical composition of two rows Apple ships in the same locale;"
            + " none is a hand translation. Exact matching prevents a similarly named editor-only"
            + " command such as `Toggle Metronome Click - Smart Tempo Editor` from being selected."
            + " Bundle derivation does not promote an unobserved native title to verified."
    )

    /// value: 컨트롤 서피스
    static let keyCommandsControlSurfaceColumnTitle = LabelSet(
        canonical: "Control Surface",
        variants: ["컨트롤 서피스", "コントロールサーフェス", "Bedienoberfläche",
                   "Superficie de control", "Surface de contrôle", "Superficie di controllo",
                   "Superfície de controle", "控制表面", "控制介面"],
        rationale: "Identifies the Key Commands assignment column before accepting the cell on the selected command row."
            + " These are the preserved Logic 12.3 build 6674 values of"
            + " KeyCommands `295.headerCell.title` (Korean: `컨트롤 서피스`); the singular German"
            + " value is intentionally not"
            + " the plural Control Surfaces application-menu title.",
        derivedFrom: "logic-canon://nibstrings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FKeyCommands.strings/en/295.headerCell.title#value",
        alsoDerivedFrom: ["logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FKeyCommands.strings/ko/295.headerCell.title#value"]
    )

    static let learnByKeyLabelCheckbox = LabelSet(
        canonical: "Learn by Key Label",
        variants: ["키 레이블로 학습", "キーのラベルで登録", "Tastenbeschriftung lernen",
                   "Aprender por etiqueta", "Apprendre par nom de touche",
                   "Apprendi da etichetta tasto", "Aprender por Etiqueta da Tecla", "通过按键标签来学习",
                   "依照按鍵標籤學習"],
        rationale: "The Key Commands checkbox `system.setup_arm_key` toggles before posting its chord,"
            + " distinguished from `키 위치로 학습` and `새로운 할당 학습` when it was read live 2026-09-14."
            + " Apple's row is KeyCommands `300557.title`, ANCHORED AT ko for the same reason as the"
            + " window title's KeyCommands `5.title`: the row has no `en` on the `strings` side.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FKeyCommands.strings/ko/300557.title#value"
    )

    static let learnNewAssignmentControl = LabelSet(
        canonical: "Learn New Assignment",
        variants: ["새로운 할당 학습", "新規割り当てを登録", "Neue Zuweisung lernen",
                   "Aprender nueva asignación", "Apprendre une nouvelle assignation",
                   "Impara nuova assegnazione", "Aprender Nova Atribuição", "学习新的分配", "學習新指定"],
        rationale: "Identifies the Key Commands control that MIDIKeyCommandSetup must arm before"
            + " sending an assignment. This is KeyCommands `100505.title`, read directly from the"
            + " preserved Logic 12.3 build 6674 bundle on 2026-11-08. It is deliberately distinct"
            + " from `Learn by Key Label` (`300557.title`); setup must exact-match the control title"
            + " and must never accept a provisional numeric AX label such as `1`.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FKeyCommands.strings/ko/100505.title#value",
        alsoDerivedFrom: ["logic-canon://nibstrings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FKeyCommands.strings/en/100505.title#value"]
    )

    static let cancelButton = LabelSet(
        canonical: "Cancel",
        variants: ["취소", "キャンセル", "Abbrechen", "Cancelar", "Annuler", "Annulla", "取消"],
        rationale: "Dialog dismissal fallback; no success state is inferred from this click. JA live-confirmed (Logic 12.3: `キャンセル`)."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://nibstrings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FAddSelToArrange.strings/en/100050.title#value"
    )

    /// #346/#350: the mandatory New Track sheet's only exit ("Create"). The modal
    /// reconciler clicks it to un-wedge Logic, then verifies via track-count
    /// readback — the click itself gates no State-A success. KO live-confirmed
    /// (Logic 12.3: `생성`); JA live-confirmed (Logic 12.3: `作成`).
    ///
    /// Spanish appears TWICE because the cited row is not the one the sheet draws in Spanish. The
    /// row is `Create#und`, and its Spanish is `creación`, a noun. A Spanish Logic 12.3 read on
    /// 2026-09-26 titles the sheet's button `Crear`, which is Apple's plain `Create` row. So in
    /// Spanish the reconciler found no button to press, and `project.new` left the sheet up (#883).
    /// Neither row fits every language: the plain `Create` row reads `Erstellen` in German, but the
    /// German sheet was read the same day as `Erzeugen`. The row stays, because it is what
    /// `derivedFrom` cites and what the offline check pins.
    static let createButton = LabelSet(
        canonical: "Create",
        variants: ["생성", "作成", "Erzeugen", "creación", "Crear", "Créer", "Crea", "Criar", "创建", "製作"],
        rationale: "Mandatory New Track sheet's only exit; reconciler-clicked, then verified by track-count readback. KO live-confirmed (Logic 12.3); JA live-confirmed (Logic 12.3: `作成`)."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control, keyed `#und` in Apple's own namespace; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Create%23und#value"
    )

    /// #346/#350: `AXDescription` that identifies the mandatory New Track sheet.
    /// An independent signal the reconciler uses to classify the sheet; on
    /// Japanese Logic 12.3 the Cancel button is enabled. Read-only classifier;
    /// KO live-confirmed (Logic 12.3: `새로운 트랙`); JA live-confirmed (Logic 12.3:
    /// `新規トラック`).
    static let newTrackSheetDescription = LabelSet(
        canonical: "New Track",
        variants: ["새로운 트랙", "新規トラック", "Neue Spur", "Nueva pista", "Nouvelle piste", "Nuova traccia", "Nova Pista", "新轨道", "新增音軌"],
        rationale: "Identifies the mandatory New Track sheet by AXDescription, independently of Cancel state; read-only classifier. KO live-confirmed (Logic 12.3); JA live-confirmed (Logic 12.3: `新規トラック`, Cancel enabled)."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://nibstrings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FBounceInPlace.strings/en/12.title#value"
    )

    /// #346/#350/#545: primary destructive button on the track-delete confirm sheets.
    ///
    /// This comment said non-English forms "are absent rather than guessed" while `삭제` and `削除`
    /// sat in the variants list immediately below it — stale safety documentation on a destructive
    /// button, found 2026-09-04 by an outside review. Corrected here rather than by deleting the
    /// variants: they may be load-bearing on a shipped path, and removing a matcher on a
    /// fail-closed delete without measuring first is the more dangerous edit of the two.
    ///
    /// What is true: the English forms are live-measured. Every other member is a value of one of
    /// the two rows this set names in `derivedFrom` and `alsoDerivedFrom` (#904) -- `삭제` and `削除`
    /// included, which are Apple's Korean and Japanese for the plain `Delete` row. Issue545's tests
    /// record those two as read off live sheets on 2026-08-17, with no observation record behind the
    /// reading; no other language has been read off a sheet. A locale whose form is genuinely absent
    /// still degrades to fail-closed structural matching; a wrong-title guess or keyboard fallback is
    /// never fabricated.
    static let deleteTracksPrimaryButton = LabelSet(
        canonical: "Delete Tracks and Content",
        variants: ["Delete", "삭제", "削除", "트랙 및 콘텐츠 삭제", "トラックとコンテンツを削除", "Spuren und Inhalte löschen", "Eliminar pistas y contenido", "Supprimer les pistes et le contenu", "Elimina tracce e contenuti", "Apagar as Pistas e o Conteúdo", "删除轨道和内容", "刪除音軌和內容", "Löschen", "Eliminar", "Supprimer", "Elimina", "Apagar", "删除", "刪除"],
        rationale: """
        Primary destructive button on a track-delete confirm sheet; the reconciler presses only the \
        classifier-bound AX element. Logic uses more than one of these sheets and they do NOT share a \
        button label: "Delete Tracks and Content" on the channel-strip sheet, and a bare "Delete" on \
        "Delete Track and Regions?" (track carries regions) and "Delete Track and Cells?" (Live Loops \
        cells) — both measured live on 12.3. The bare label is why #545 happened: the structural \
        fallback tested `hasPrefix("Delete ")`, with a trailing space, which "Delete" does not satisfy, \
        so those sheets classified as unknown and were left on screen. Accepting the bare label is safe \
        because `decide` only confirms a delete when `isDeleteContext` is true and preflight never acts \
        on `.deleteConfirm` at all.

        NOT MEASURED on record outside English. A revision of this set carried 삭제 and 削除 translated by hand \
        rather than read from the live sheet — the one thing the header of this file forbids, and \
        forbids because a hand translation was already wrong here once (New is 신규, not the 새로 만들기 \
        a translator reaches for). Since 2026-09-28 every non-English member is a value of one of the \
        two rows this set names, read out of Logic's own tables rather than typed: \
        DeleteChannelStrips.strings 30.title for the channel-strip sheet's button, and the plain \
        `Delete` row of Logic.framework's Localizable.strings, the table the Regions and Cells alerts' \
        own text is in, for the bare one. Which row that bare button reads is not identified; the other \
        English `Delete` titles in Logic's tables agree with this one in all ten locales except one \
        Portuguese dialog title and the `#key` and `#und` namespaces. Issue545DeleteConfirmBareLabelTests \
        says the Korean and Japanese forms were read off live sheets on 2026-08-17; no observation \
        record carries that reading. No German, Spanish, French, Italian, Portuguese or Chinese sheet \
        has been read, so in those languages a delete sheet now classifies as a delete confirmation \
        on Apple's word rather than on a reading (#904).
        """,
        derivedFrom: "logic-canon://nibstrings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FDeleteChannelStrips.strings/en/30.title#value",
        alsoDerivedFrom: ["logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Delete#value"]
    )

    static let saveConfirmationButton = LabelSet(
        canonical: "Save",
        variants: ["저장", "OK", "확인", "Sichern", "Guardar", "Enregistrer", "Salva", "Salvar", "保存", "儲存"],
        rationale: "Exact commit-button titles read from the OKButton under the save-panel window in each project lifecycle census. Retain OK alternatives for compatibility. The caller requires a structurally classified panel and one matching button, then verifies the file."
    )

    /// The channel configurations a stock plug-in can be inserted as, in the order tried.
    ///
    /// These were four INLINE declarations carrying two languages each -- `Stereo`/`스테레오`,
    /// `Mono`/`모노` and so on. Inline is a shape the projection reads but cannot name, so they
    /// appeared in the ledger as `inline:Stereo` and could never be pointed at from anywhere.
    /// Named and derived on 2026-09-18 (#892); the order is unchanged, which is what the
    /// `leafChoice` single-item rule depends on.
    ///
    /// Measured live the same day on a Korean Logic 12.3: the insert menu's format submenu answers
    /// `스테레오 | 듀얼 모노`, which is the one step of a plug-in insert path that IS localized.
    /// Every category above it -- `Utility`, `Dynamics`, `EQ`, `Audio Units` -- is English on that
    /// same Korean Logic.
    static let pluginFormatStereo = LabelSet(
        canonical: "Stereo",
        variants: ["스테레오", "ステレオ", "Estéreo", "Stéréo", "立体声", "立體聲"],
        rationale: "Plugin format leaf after exact plugin selection. Derived from the row Apple "
            + "keys it under so every language Logic ships is covered.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Stereo#value"
    )

    static let pluginFormatMono = LabelSet(
        canonical: "Mono",
        variants: ["모노", "モノラル", "单声道", "單聲道"],
        rationale: "Plugin format leaf after exact plugin selection. Derived from the row Apple "
            + "keys it under so every language Logic ships is covered.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Mono#value"
    )

    static let pluginFormatMonoToStereo = LabelSet(
        canonical: "Mono->Stereo",
        variants: ["모노->스테레오", "モノラル->ステレオ", "Mono->Estéreo", "Mono->Stéréo", "单声道->立体声", "單聲道->立體聲"],
        rationale: "Plugin format leaf after exact plugin selection. Derived from the row Apple "
            + "keys it under so every language Logic ships is covered.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Mono-%3EStereo#value"
    )

    static let pluginFormatDualMono = LabelSet(
        canonical: "Dual Mono",
        variants: ["듀얼 모노", "デュアルモノ", "Monokanäle", "Mono dual", "双单声道", "雙單聲道"],
        rationale: "Plugin format leaf after exact plugin selection. Derived from the row Apple "
            + "keys it under so every language Logic ships is covered.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Dual%20Mono#value"
    )

    static let pluginFormatLeafPriority: [LabelSet] = [
        pluginFormatStereo,
        pluginFormatMono,
        pluginFormatMonoToStereo,
        pluginFormatDualMono,
    ]


    // MARK: - Read-only locator labels (Phase 2, issue #60)
    //
    // The label sets below back read-only AX locators / state extractors. None
    // of them gate a State-A success: they identify which control to read, or
    // classify a description string. Mutating callers still verify via
    // independent readback. They are centralized here so the EN/KO token pairs
    // live in one audited place; each preserves the EXACT match mode and token
    // order of its original call site.

    // --- Transport control identification (read-only, `.contains` semantics) ---

    static let transportPlayControl = LabelSet(
        canonical: "play",
        variants: [
            "재생", "再生", "Wiedergabe", "reproducir", "lecture", "riproduci", "reproduzir", "播放",
            "Reproduz",
            "Reproducir",
            "Lecture",
            "Riproduci",
        ],
        rationale: "Identifies the Play transport control when reading TransportState; read-only."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py."
            + " #1060: a Portuguese Logic 12.3 describes the control bar's Play checkbox `Reproduz` (read 2026-09-29), the pt value of `StrTransportBtns|||Play`, where `play` says `reproduzir`; neither the `.exactStrict` finder nor the containment read found it, so play and stop fell to the MCU rung. The control-bar row is named in alsoDerivedFrom and held to every locale by the same guard; in the other nine it agrees with `play` up to case.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/play#value",
        alsoDerivedFrom: ["logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/pt/StrTransportBtns%7C%7C%7CPlay#value"]
    )

    static let transportRecordControl = LabelSet(
        canonical: "Record",
        variants: ["녹음", "録音", "Aufnahme", "Grabar", "Enregistrement", "Enregistrer", "Registra", "Grava", "Gravar", "录音", "錄音", "錄製"],
        rationale: "Identifies the Record transport control; excluded by arm-tokens at the call site; read-only."
            + " #1939: Logic 13.0 describes the control bar's Record checkbox `Enregistrer`, `Gravar` and `錄製`"
            + " (fr-FR, pt-BR, zh-TW censuses of 2026-12-12, AXDescription). `Enregistrement` and `錄音` survive only"
            + " as the head of that checkbox's AXHelp, which the finder does not read, so the `.exactStrict`"
            + " description match found nothing in those languages. The 12.3 strings stay as Apple's row values."
            + " Apple's row is Localizable `StrTransportBtns|||Record`, the label the control bar draws:"
            + " it was read live on 2026-09-28 as `Enregistrement`, `Grava` and `錄音` on a French,"
            + " Portuguese and Traditional Chinese Logic 12.3. Until #1028 P1b the set held MALiveLoopsUI"
            + " `record` (`enregistrer`, `gravar`, `錄製`), a row the ten-locale derivation check passed and"
            + " the control bar does not show in those three languages, so the record-arm setup read the"
            + " transport as unreadable there and answered verify_environment_unavailable. The other seven"
            + " values equal the old members up to case, and every comparison is case-insensitive.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/StrTransportBtns%7C%7C%7CRecord#value"
    )

    static let transportCycleControl = LabelSet(
        canonical: "cycle",
        variants: ["loop", "사이클", "サイクル", "Ciclo", "Repetição", "循环", "循環"],
        rationale: "Identifies the Cycle/Loop transport control; read-only."
            + " Extended on 2026-09-26 to every locale Logic ships by reading the row Apple keys this control keyed `StrTransportBtns|||Cycle` in Apple's own transport-button namespace; the strings this label already carried are each one of that row's own values or a tolerance spelling kept beside them, so nothing measured was dropped and nothing was typed. `loop` stays: it is the tolerance the containment consumers in AXValueExtractors and AccessibilityChannel+Transport matched before, and no row's value. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/StrTransportBtns%7C%7C%7CCycle#value"
    )

    /// Japanese Logic labels this control with ONE compound string, `メトロノームクリック`,
    /// not with either half. Matching here is `.exactStrict`, so `メトロノーム` and `クリック`
    /// alone find nothing on a Japanese install — measured live 2026-08-10 by switching the
    /// application to Japanese and enumerating the control bar's 90 checkboxes.
    ///
    /// The two halves are kept: Logic uses bare `クリック` on other surfaces, and a label that
    /// costs nothing to carry should not be removed on the strength of one build.
    /// The Control Bar's count-in checkbox.
    ///
    /// Every variant here is Apple's own, read off `StrTransportBtns|||Count In` in the ten
    /// locales Logic ships — not translated, not typed. Before 2026-09-16 the transport table
    /// carried `("카운트 인", "Count In")` and nothing else, so count-in was unreachable in the
    /// other eight languages.
    /// The plug-in menu's Audio Units category.
    ///
    /// Apple's own, from the `Audio Units` key. Only Chinese translates it, which is exactly why
    /// `titles.contains("Audio Units")` looked safe and was not: the plug-in menu could not be
    /// recognised on a Chinese Logic, and nobody had run one.
    static let pluginMenuAudioUnits = LabelSet(
        canonical: "Audio Units",
        variants: ["音频单元", "音訊單元"],
        rationale: "Derived from Apple's `Audio Units` across the ten locales Logic ships; only zh_CN and zh_TW differ (Logic 12.3 build 6674). Cited in docs/observations/2026-09-16-two-languages-was-the-whole-design.json."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Audio%20Units#value"
    )

    /// The plug-in menu's Audio Units entry in a language where Logic does not make it a submenu.
    ///
    /// Logic draws this part of the menu from Apple's `Audio Units:` row followed by a manufacturer,
    /// and splits that path on the ASCII colon. Nine languages' rows carry one, so they draw an
    /// `Audio Units` item (`pluginMenuAudioUnits`) with a submenu per manufacturer -- the French
    /// row `Audio Units\u{00A0}:` is why its item is drawn `Audio Units ` with a trailing space.
    /// zh_TW's row is `音訊單元：` with a FULL-WIDTH colon, so nothing splits: a zh_TW Logic 12.3
    /// drew `音訊單元：Apple`, `音訊單元：iZotope` and `音訊單元：Native Instruments` as flat items
    /// on 2026-09-26, and no `音訊單元` item at all. So this set is matched as a PREFIX, and only
    /// the row's own values are in it.
    static let pluginMenuAudioUnitsManufacturerItem = LabelSet(
        canonical: "Audio Units:",
        variants: ["Audio Units\u{00A0}:", "音频单元:", "音訊單元："],
        rationale: "Derived from Apple's `Audio Units:` row across the ten locales Logic ships (Logic 12.3 build 6674): en, ko, ja, de, es, it and pt are `Audio Units:`, fr is `Audio Units` U+00A0 `:`, zh_CN `音频单元:` and zh_TW `音訊單元：` with U+FF1A. The zh_TW plug-in menu was read live on 2026-09-26 by Scripts/livekit/probe_993_1004_nbsp_labels_as_drawn.py: its tail was the three manufacturer items with this prefix and no Audio Units item, which is what left the product unable to recognise the menu there. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Audio%20Units%3A#value"
    )

    /// The plug-in menu's Utility category.
    ///
    /// NOT derivable: no `.strings` or QuickHelp key holds `Utility`, so this is the other half of
    /// the axis -- a label that exists only as a runtime reading. The Korean was read off a live
    /// menu; the other eight locales are unmeasured and that is visible here rather than hidden in
    /// a `||` chain.
    static let pluginMenuUtility = LabelSet(
        canonical: "Utility",
        variants: ["유틸리티", "ユーティリティ", "UTILIDADES", "UTILITAIRE", "UTILITÁRIO", "实用工具", "實用"],
        rationale: "Absent from every canonical corpus, so measured rather than derived. Korean read off a live plug-in menu; the remaining locales are unmeasured. Carried as a LabelSet so the gap is countable instead of living in a hard-coded `||`."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/UTILITY#value"
    )

    static let transportCountInControl = LabelSet(
        canonical: "Count In",
        variants: ["Einzählen", "Compás de entrada", "Décompte", "Precount", "カウントイン", "카운트 인", "Contagem preparatória", "预备", "預備拍"],
        rationale: "Derived from Apple's own StrTransportBtns|||Count In across all ten locales Logic ships (Logic 12.3 build 6674). Cited in docs/observations/2026-09-16-two-languages-was-the-whole-design.json."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control, keyed `StrTransportBtns` in Apple's own namespace; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/StrTransportBtns%7C%7C%7CCount%20In#value"
    )

    static let transportMetronomeControl = LabelSet(
        canonical: "metronome",
        variants: ["click", "Metronome Click", "메트로놈 클릭", "메트로놈", "클릭", "メトロノームクリック", "メトロノーム", "クリック",
                   "Metronom", "Metrónomo", "Métronome", "Metronomo", "Metrônomo",
                   "节拍器", "節拍器"],
        rationale: "Identifies the Metronome/Click transport control; read-only."
            + " The English own Control Bar AXCheckBox is titled and described `Metronome Click`"
            + " in docs/observations/evidence/2026-09-12-en-US-navigation-free.census.json; the KO"
            + " own checkbox is `메트로놈 클릭` in docs/observations/evidence/2026-09-05-ko-KR-navigation-free.census.json."
            + " Retain those observed compounds for exact checkbox reads, not only their substring fragments."
            + " Matching is `containsAny` over a lowercased description and is"
            + " DIACRITIC-SENSITIVE, so the seven members it had reached English, Korean and"
            + " Japanese and nothing else: German renders `Metronom-Klick`, which contains neither"
            + " `metronome` nor `click`, and French `Métronome` differs from `metronome` by an"
            + " accent this comparison respects. `transport.get_state.isMetronomeEnabled` was"
            + " therefore never set in de, es, fr, it, pt or either Chinese -- a plural-looking"
            + " set that reached three languages. Apple's row adds the other seven; the `click`"
            + " members predate it and stay, because the control is named for either word.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Metronome#value"
    )

    static let transportAutopunchControl = LabelSet(
        canonical: "Autopunch",
        variants: ["Auto Punch", "Auto-Punch", "오토펀치", "オートパンチ", "Pinchazo preprogramado", "Punch automatico", "Punch automático", "自动插入", "自動錄音", "自動插錄"],
        rationale: "Locates Logic's Control Bar Autopunch checkbox for AXPress; State A is still gated by readback."
            + " Extended on 2026-09-26 to every locale Logic ships by reading the row Apple keys this control keyed `StrTransportBtns|||Autopunch` in Apple's own transport-button namespace; the strings this label already carried are each one of that row's own values or a tolerance spelling kept beside them, so nothing measured was dropped and nothing was typed. `Auto Punch` and `Auto-Punch` stay as the tolerance spellings they were. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/StrTransportBtns%7C%7C%7CAutopunch#value"
    )

    /// Record-arm disambiguation tokens. Their PRESENCE on a Record control
    /// EXCLUDES it from being treated as the transport Record button.
    static let transportRecordArmExclusion = LabelSet(
        canonical: "arm",
        variants: ["활성화"],
        rationale: "Negative guard: distinguishes per-track record-arm from transport Record; read-only."
    )

    static let tempoFieldLabel = LabelSet(
        canonical: "tempo",
        variants: ["bpm", "템포", "テンポ", "Ritmo", "Andamento", "速度", "拍速"],
        rationale: "Identifies a tempo text field/slider description; read-only."
            + " Extended on 2026-09-26 to every locale Logic ships by reading the row Apple keys this control keyed `Tempo#mti` in Apple's own namespace, the row tempoSliderContainsLabel already cites; the strings this label already carried are each one of that row's own values or a tolerance spelling kept beside them, so nothing measured was dropped and nothing was typed. `bpm` stays: it is the tolerance the containment consumer in AXValueExtractors matched before, and no row's value. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Tempo%23mti#value"
    )

    static let playheadPositionFieldLabel = LabelSet(
        canonical: "position",
        variants: ["playhead position", "재생헤드 위치", "再生ヘッドの位置", "Position der Abspielposition",
                   "Posición del cursor de reproducción", "Position de la tête de lecture",
                   "Posizione testina di riproduzione", "Posição do Cursor de Reprodução",
                   "播放头位置", "播放磁頭位置"],
        rationale: "Identifies the playhead position text field description; read-only. Uses the existing Playhead Position group's Logic.framework row, not the unrelated Live Loops start-position choice. The generic English position containment tolerance and original Korean reading remain. Static derivation does not establish native text-field publication in every locale.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Playhead%20Position#value"
    )

    /// The Japanese form is `再生ヘッドの位置`, WITH the `の`. `再生ヘッド位置`
    /// stood here and was a translation, not a reading: on a ja-JP Logic 12.3
    /// (build 6674) the group's AXDescription is `再生ヘッドの位置`, and this set
    /// is read with `.exactStrict` — whole-string equality — so the old spelling
    /// could never match. The group was therefore unfindable on a Japanese UI,
    /// and with it the bar/beat component sliders every transport read and
    /// `goto_position` resolve through. Measured 2026-09-05 in the arrange
    /// census; the two sliders inside it are `bar` and `beat` in both locales,
    /// which is why only this one line was wrong.
    static let playheadPositionGroupLabel = LabelSet(
        canonical: "playhead position",
        variants: ["재생헤드 위치", "再生ヘッドの位置", "Position der Abspielposition",
                   "Posición del cursor de reproducción", "Position de la tête de lecture",
                   "Posizione testina di riproduzione", "Posição do Cursor de Reprodução",
                   "播放头位置", "播放磁頭位置"],
        rationale: "Identifies Logic 12.3's Playhead Position AXGroup before resolving its bar/beat component sliders."
            + " Read `.exactStrict`, so EVERY bar and beat reading in a language this set does not"
            + " carry was unreachable -- the group is never found, and the transport position and"
            + " the goto_position readback are gone rather than degraded. It carried three"
            + " languages until 2026-09-18, and German was missing with its value already written"
            + " down in this repository: the de-DE arrange-transport census of 2026-09-12 records"
            + " `Position der Abspielposition`, and check-livekit-locale-aliases.py reports a"
            + " measured spelling the policy lacks as a WARNING and exits 0, which is how it"
            + " stayed out. Ten locales now, from Apple's row.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Playhead%20Position#value"
    )

    /// Logic's region AXDescription, as the TEMPLATE Apple ships rather than as four regexes.
    ///
    /// `parseRegionBars` carried one hand-written pattern per language and had four of the ten:
    /// Korean, English, Japanese, German. Each was added the day somebody hit its absence -- the
    /// Japanese one on 2026-09-06, when recognising a region and failing to read its bars returned
    /// `startBar: -1, endBar: -1` for the only region in the campaign project.
    ///
    /// They are not four sentences. They are one row, and the row has ten values:
    ///
    ///     en  Region starts at %@ and ends at %@
    ///     ko  리전은 %@에서 시작하여 %@에서 끝납니다.
    ///     ja  リージョンの開始位置は%@、終了位置は%@です
    ///     de  Region beginnt bei %@ und endet bei %@
    ///
    /// `%@` expands to a number AND a unit -- `128 bars`, `1 마디 `, `2 小節 `, and in German a
    /// unit INFLECTED by the number (`1 Takt ` beside `2 Takte `). So a pattern built from this
    /// template anchors on the literal text around the placeholders and lets the unit fall inside
    /// `.*?`, which is exactly what the four hand-written patterns each worked out separately.
    ///
    /// Verified before the change, against the four sentences this product has actually seen: all
    /// four parse, the three tolerances the English pattern carried (a doubled space, lowercase,
    /// no unit at all) survive, and the `Chord group starts at %@ and ends at %@` sentence -- a
    /// near-twin with its own row -- is refused by all ten patterns.
    static let regionBarsSentence = LabelSet(
        canonical: "Region starts at %@ and ends at %@",
        variants: ["리전은 %@에서 시작하여 %@에서 끝납니다.", "リージョンの開始位置は%@、終了位置は%@です", "Region beginnt bei %@ und endet bei %@", "El pasaje comienza en %@ y termina en %@", "La région commence à %@ et se termine à %@", "Inizio regione: %@; fine regione: %@", "A região começa em %@ e termina em %@", "片段开始于 %@，结束于 %@", "區段起始於 %@，並結束於 %@"],
        rationale: "The sentence Logic renders as a region's AXDescription, in every locale it ships. `AXLocalePolicy.regionBarsPatterns()` turns each into the regex that reads the two bar numbers out of it; the four hand-written patterns this replaces covered four languages. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Region%20starts%20at%20%25%40%20and%20ends%20at%20%25%40#value"
    )

    /// One regex per locale, built from `regionBarsSentence`.
    ///
    /// The transform: split the template on `%@`, escape each literal chunk, let every run of
    /// whitespace inside a chunk match one-or-more, and put `\s*(\d+)` where each placeholder was
    /// with a lazy `.*?` between them for the unit. The whitespace rule is what keeps the English
    /// tolerance the hand-written pattern had; on Korean, Japanese and Chinese it is inert.
    ///
    /// A template without exactly two placeholders yields nothing rather than a half-pattern, and
    /// `Issue778RegionBarsLocaleTests` asserts the count comes back equal to the number of labels
    /// -- silence here would otherwise be a language quietly dropping out.
    static func regionBarsPatterns() -> [String] {
        regionBarsSentence.labels.compactMap { template in
            let parts = template.components(separatedBy: "%@")
            guard parts.count == 3 else { return nil }
            func chunk(_ literal: String) -> String {
                literal.split(whereSeparator: { $0.isWhitespace })
                    .map { NSRegularExpression.escapedPattern(for: String($0)) }
                    .joined(separator: "\\s+")
            }
            // `(?:[^\\d\\s]+\\s+)?` is the unit BEFORE the number. Logic writes it on both sides of
            // the placeholder -- `Region starts at 1 bar` and `Region starts at bar 1` are both
            // strings this product has had to read -- and the hand-written English pattern carried
            // an optional `bar ` prefix for exactly that. Deriving the pattern without it narrowed
            // English, and CI caught it: `testAccessibilityChannelAXBackedRegionReadAcceptsPlural
            // TracksContentsLabel` reads `at bar 1` and went to (-1, -1).
            //
            // One token, anchored immediately after the literal, so it cannot run off into the
            // rest of the sentence.
            let number = "\\s*(?:[^\\d\\s]+\\s+)?(\\d+)"
            return "(?i)" + chunk(parts[0]) + number + ".*?" + chunk(parts[1]) + number
        }
    }

    // --- Cycle-locator text fields (read-only, `.contains` on AXDescription) ---
    //
    // `setCycle`'s AX path scans the transport bar for two text fields whose descriptions name
    // the cycle and a side. The six literals that stood here -- `cycle`/`사이클`, `start`/`시작`,
    // `end`/`끝` -- were a two-language guess, and one of them is a value of nothing: `끝` is
    // carried by no row in Apple's ten-locale corpus (Apple's `End` is `종료`). Measured on
    // 2026-09-18 by walking all 1334 elements a running Logic 12.3 ko-KR exposes: exactly two
    // name the cycle, the control-bar AXCheckBox `사이클` and the ruler's AXLayoutItem
    // `사이클 리전`, and NEITHER is a text field -- with the LCD in `비트 및 프로젝트` this AX
    // path cannot resolve at all and the osascript fallback carries the operation. So these sets
    // widen a path this repository has never seen resolve; `끝` is kept rather than corrected so
    // that the change can only add.
    //
    // The four English direction words the literals carried -- `in`, `left`, `out`, `right` --
    // are NOT carried forward. They are values of no row Apple ships, the ledger's list of
    // literals answered nowhere in Logic may only shrink, and `in` is two letters that sit
    // inside Spanish `Fin`, Italian `Fine` and Portuguese `Fim`, so carrying it beside ten
    // locales would have made a Latin-locale cycle-END field answer the START test. This
    // narrows the matcher on a path that, as measured above, resolves to nothing.
    //
    // The call site still tests END before START. Neither side's labels are a substring of the
    // other's, so the order does not decide anything today; it is fixed so that a description
    // naming both sides classifies the same way every run rather than by field order.

    static let cycleRangeLabel = LabelSet(
        canonical: "Cycle",
        variants: ["사이클", "サイクル", "Ciclo", "Repetição", "循环", "循環"],
        rationale: "Names the cycle in a transport-bar text field description; read-only locator, ANDed with a side. Derived from Apple's own row, checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Cycle#value"
    )

    static let cycleRangeStart = LabelSet(
        canonical: "Start",
        variants: ["시작", "開始", "Inicio", "Départ", "Inizio", "Iniciar", "开始"],
        rationale: "Names the START side of the cycle range; read-only locator, ANDed with `cycleRangeLabel` and tested only after the end side has been ruled out. The shipped literal also carried `in` and `left`; both are dropped, because neither is a value of any row Apple ships and `in` is a two-letter containment fragment that sits inside Spanish `Fin`, Italian `Fine` and Portuguese `Fim`. Derived from Apple's own row, checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Start#value"
    )

    static let cycleRangeEnd = LabelSet(
        canonical: "End",
        variants: ["종료", "終了", "Ende", "Fin", "Fine", "Fim", "结束", "結束", "끝"],
        rationale: "Names the END side of the cycle range; read-only locator, ANDed with `cycleRangeLabel` and tested BEFORE the start side. `끝` is the shipped Korean literal and is the value of no row in Apple's ten-locale corpus -- kept rather than replaced by `종료` so this change cannot narrow a Korean match somebody may have relied on. The shipped `out` and `right` are dropped for the same reason `in` and `left` are: Apple ships neither as this control's value, and the ledger's list of literals answered nowhere in Logic may only shrink. Derived from Apple's own row, checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/End#value"
    )

    // --- Control-bar slider locators (read-only, verbatim `.exactStrict`) ---

    static let controlBarGroupLabel = LabelSet(
        canonical: "control bar",
        variants: ["컨트롤 막대", "コントロールバー", "Steuerungsleiste", "Barra de controles", "Barre des commandes", "Barra di controllo", "Barra de Controle", "控制条", "控制列"],
        rationale: "Identifies the control-bar AXGroup by description; read-only locator. German read 2026-09-12 off the de-DE navigation-free census (#876): two AXGroups carry `Steuerungsleiste` as their AXDescription, the same count as the en-US `Control Bar` rows."
            + " Extended on 2026-09-16 to every locale Logic ships from the `Control Bar#acc` row. Re-derived on 2026-09-25 (#979) from `StrTabBtnLabel|||Control Bar`, because a Portuguese Logic read live describes the control bar as `Barra de Controles`, the value of that row, where `Control Bar#acc` says `Barra de Controle`. Portuguese carries no member of its own: `Barra de Controles` equals the Spanish member ignoring case, which is how this label is matched, and a second spelling differing only by case is what check-probe-product-drift.py refuses. `Barra de Controle`, the Portuguese value of `Control Bar#acc`, stays a member: it matched before the re-derivation, which moved a citation and was not to narrow what matches, and no reading shows the string cannot appear. Read live in all ten locales, the control bar's description equals this row in each (docs/observations/2026-09-25-979-<locale>-main-window-areas-by-row.json). Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/StrTabBtnLabel%7C%7C%7CControl%20Bar#value"
    )

    static let barSliderLabel = LabelSet(
        canonical: "bar",
        variants: ["마디", "Takt", "compás", "mesure", "misura", "compasso", "小节", "小節"],
        rationale: "Identifies the bar slider in the control bar; verbatim description match; read-only."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/bar#value"
    )

    static let beatSliderLabel = LabelSet(
        canonical: "beat",
        variants: ["비트", "ビート", "Schlag", "Tiempo", "Temps", "Battito", "Batida",
                   "节拍", "節拍"],
        rationale: "Identifies the beat slider in the control bar; verbatim description match; read-only."
            + " Two languages until 2026-09-18, beside a bar slider the same reader resolves: the"
            + " de-DE census of 2026-09-12 lists `Schlag` and the policy did not carry it. Ten"
            + " locales now, from Apple's row.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Beat#value"
    )

    static let subdivisionSliderLabel = LabelSet(
        canonical: "division",
        variants: ["디비전", "ディビジョン", "Rasterwert", "división", "divisione", "divisão", "个等份", "細分"],
        rationale: "Identifies the subdivision slider in the Playhead Position group; verbatim description match; read-only. Korean read live 2026-09-14 on Logic 12.3 (6674): the group exposes this slider ONLY while the control bar's display mode is `비트` / Beats — in the default `비트 및 프로젝트` it has two children, bar and beat."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/division#value"
    )

    static let tickSliderLabel = LabelSet(
        canonical: "tick",
        variants: ["틱", "tic", "coche"],
        rationale: "Identifies the tick slider in the Playhead Position group; whole description match; read-only. Measured in the same live reading as the subdivision slider, and present under the same condition: display mode `비트` / Beats. For this bars/beats path, TransportSegmentedScrubberCell uses the inherited singular tick description from TransportDisplayClockFormatter and Logic.framework's bundle. Its `tick` row supplies the ten locale values in Logic 12.3 (6674); canonical `tick` also covers case-only `Tick`. Japanese is `tick` and French is `coche`, not MAApplication's values. Source and bundle derivation do not claim native Japanese/French readback or qualification of every display mode.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/tick#value"
    )

    /// The current project-key popup; its observed value remains opaque and localized.
    static let keySignaturePopupLabel = LabelSet(
        canonical: "Key Signature",
        variants: ["조표", "キー", "Tonart", "Armadura", "Armature", "Armatura", "调号", "調號"],
        rationale: "Identifies the key-signature AXPopUpButton by its complete description under the already bound control bar; read-only. The archived 2026-09-12 en-US/de-DE navigation-free censuses place Key Signature and Tonart at the same nested control-bar popup path. Descriptions are derived from Apple's own Key Signature row in Logic.framework; other locales are not claimed as live readings. Spanish and Portuguese share Armadura, so only one member is carried.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Key%20Signature#value"
    )

    /// The control bar's display-mode popup, and the mode whose Playhead Position group exposes all
    /// four position components. Read-only locator plus the item title a caller would pick.
    static let displayModePopupLabel = LabelSet(
        canonical: "display mode",
        variants: ["표시 모드", "表示モード", "Anzeigemodus", "Modo de visualización", "Mode d’affichage", "Modalità di visualizzazione", "Modo de visualização", "显示模式", "顯示模式"],
        rationale: "Identifies the control bar's display-mode AXPopUpButton by description. Read live 2026-09-14 on a Korean Logic 12.3; it is the control that decides how many position components the Playhead Position group exposes."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Display%20Mode#value"
    )

    /// The menu item is the row `Beats`. `beats` is the unit after a number and differs from it in
    /// Japanese (拍) and Simplified Chinese (个节拍): with that row the item was never found there, and
    /// every exact position, recording and MIDI export failed (ja-JP, 2026-12-25). German has Beats and Schläge.
    static let beatsDisplayModeItem = LabelSet(
        canonical: "Beats",
        variants: ["비트", "ビート", "Tiempos", "Temps", "Battiti", "Batidas", "节拍", "節拍"],
        rationale: "The display-mode menu item whose Playhead Position group exposes bar, beat, division and tick. Read live 2026-09-14: selecting it by title moved the group from two named sliders to four, and its own AXValueDescription from `4 마디 1 비트 ` to `4 마디 1 비트 1 디비전 1 틱 `."
            + " Ten locales from Apple's row `Beats`, the sibling of `Beats & Project` in the same menu; German says Beats.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Beats#value"
    )

    static let beatsUnitWord = LabelSet(
        canonical: "beats",
        variants: ["비트", "拍", "Schläge", "tiempos", "temps", "battiti", "batidas", "个节拍", "節拍"],
        rationale: "The unit after a number of beats, as in the help of a chord group; matched at the start of the word after the number, read-only.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/beats#value"
    )

    /// Tempo slider description for `findTempoSlider` (verbatim `.exactStrict`).
    /// Includes `bpm` because that locator explicitly accepts `desc == "bpm"`.
    static let tempoSliderLabel = LabelSet(
        canonical: "tempo",
        variants: ["bpm", "템포", "テンポ", "Ritmo", "Andamento", "速度", "拍速"],
        rationale: "Identifies the tempo slider; verbatim (lowercased) description match; read-only. Japanese added 2026-09-07 by aligning the en-US and ja-JP navigation-free censuses of 2026-09-05 (#795): 1005 of 1031 rows align as matching blocks, and this label's element was read at the Control Bar tempo slider."
            + " Extended on 2026-09-26 to every locale Logic ships by reading the row Apple keys this control keyed `Tempo#mti` in Apple's own namespace, the row tempoSliderContainsLabel already cites; the strings this label already carried are each one of that row's own values or a tolerance spelling kept beside them, so nothing measured was dropped and nothing was typed. `bpm` stays, and the consumer's `.exactStrict` match is unchanged: a derived value matches the whole lowercased description, not a fragment of it. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Tempo%23mti#value"
    )

    /// Tempo slider description for the read-only `extractTransportState` slider
    /// loop, which historically matched ONLY `tempo`/`템포` via `.contains`
    /// (NOT `bpm`). Kept distinct from `tempoSliderLabel` to preserve behavior.
    static let tempoSliderContainsLabel = LabelSet(
        canonical: "tempo",
        variants: ["템포", "テンポ", "Ritmo", "Andamento", "速度", "拍速"],
        rationale: "Identifies the tempo slider in TransportState extraction; substring match without bpm; read-only."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control, keyed `#mti` in Apple's own namespace; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Tempo%23mti#value"
    )

    /// #109: arrange Horizontal-Zoom slider (writable AXValue). Corpus row values +
    /// two legacy KO tolerance spellings; matched by description substring.
    static let horizontalZoomSlider = LabelSet(
        canonical: "Horizontal Zoom",
        variants: ["가로 확대/축소", "가로 확대", "横方向にズーム", "수평 확대/축소", "Horizontal-Zoom", "Zoom horizontal", "Zoom orizzontale", "水平缩放", "水平縮放"],
        rationale: "Locates the arrange horizontal-zoom AXSlider for verified set_zoom writes; description substring match. Japanese added 2026-09-07 by aligning the en-US and ja-JP navigation-free censuses of 2026-09-05 (#795): 1005 of 1031 rows align as matching blocks, and this label's element was read at the arrange horizontal-zoom slider."
            + " Extended from the Logic 12.3 (6674) Localizable.strings Horizontal Zoom row to all ten corpus locales. Static horizontal-slider construction supports this row for its tooltip; archived en/ko/ja/de Arrange AXSlider descriptions and help corroborate the values. The two legacy Korean spellings remain tolerance, not row values. This derivation does not newly qualify ten-locale runtime behavior.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Horizontal%20Zoom#value"
    )

    /// Own arrange vertical-zoom slider; exact description identifies a held viewport control.
    static let verticalZoomSlider = LabelSet(
        canonical: "Vertical Zoom",
        variants: ["수직 확대/축소", "縦方向にズーム", "Vertikal-Zoom", "Zoom vertical",
                   "Zoom verticale", "垂直缩放", "垂直縮放"],
        rationale: "Exact own AXSlider description for selection-owned viewport restoration. Values read from the installed Vertical Zoom row; static derivation is not ten-locale native qualification.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Vertical%20Zoom#value"
    )

    // --- Track-header read-only locators ---

    /// The suffix Logic appends to the arrange window's title. Measured live on 2026-08-11: an
    /// English Logic shows `Untitled 55 - Tracks` and a Korean one `Untitled 55 - 트랙`
    /// (U+D2B8 U+B799). `project.new` uses this suffix as its witness that a project was created, so
    /// an English-only literal made the operation report failure for a project it had just created —
    /// the #516 regression, still live for anyone not running Logic in English.
    static let arrangeWindowTitleSuffix = LabelSet(
        canonical: "Tracks",
        variants: ["트랙", "トラック", "Spuren", "Pistas", "Pistes", "Tracce", "轨道", "音軌"],
        rationale: "Witnesses that an arrange window exists after project.new; read-only classification."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control, keyed `StrTabBtnLabel` in Apple's own namespace; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/StrTabBtnLabel%7C%7C%7CTracks#value"
    )

    static let trackMuteButton = LabelSet(
        canonical: "Mute",
        variants: ["음소거", "ミュート", "Ton aus", "Stumm", "Silenciar", "Muet", "Muto", "静音", "靜音"],
        rationale: "Identifies the track Mute button by description substring; read-only state extraction. Japanese added 2026-09-07 by aligning the en-US and ja-JP navigation-free censuses of 2026-09-05 (#795): 1005 of 1031 rows align as matching blocks, and this label's element was read at the inspector strip's mute button. German read 2026-09-12 by aligning the en-US and de-DE navigation-free censuses of that day (#876): 1986 aligned pairs with 13 base and 2 target rows unplaced, and this label's string was read off a de-DE element whose AX role its own name requires."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control, keyed `#acc` in Apple's own namespace; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py."
            + " Derived on 2026-09-27 from a SECOND row as well (#291): the track header and the Mixer strip use different rows in German. On a German Logic 12.3 read that day the header's Mute checkbox is described `Stumm` on all 19 tracks, which is the German value of the plain `Mute` key of the same Localizable.strings, while `Mute#acc` says `Ton aus`, which is how the de-DE census of 2026-09-12 read the Mixer strip's Mute. With only `Mute#acc` the header-mute lookup found no button in German. `Ton aus` stays for the Mixer. The plain row was chosen over the other rows whose German is also `Stumm` because a Portuguese Logic read the same day describes the header Mute `Silenciar`, the plain row's Portuguese value, where `Mute#acc` and the TrackHeaderConfig rows say `Mute`; the two rows part only in German and Portuguese. Three rows the Portuguese reading leaves standing (SongSettingsMovie, MAPlaySurface and MAStepSequencer) carry the same ten values as this one, so no reading can choose between them; this one is in the table the Mixer's row already comes from.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Mute%23acc#value",
        alsoDerivedFrom: ["logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Mute#value"]
    )

    static let trackSoloButton = LabelSet(
        canonical: "Solo",
        variants: ["솔로", "ソロ", "Assolo", "独奏", "獨奏"],
        rationale: "Identifies the track Solo button by description substring; read-only state extraction."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control, keyed `#acc` in Apple's own namespace; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Solo%23acc#value"
    )

    static let trackRecordButton = LabelSet(
        canonical: "Record",
        variants: ["Rec", "녹음 활성화", "레코드 활성화", "Aufnahme", "녹음", "録音", "Grabar", "Enregistrement", "Registra", "Gravação", "录音", "錄音"],
        rationale: "Identifies the track Record/arm button by description substring; read-only state extraction. German read 2026-09-12 by aligning the en-US and de-DE navigation-free censuses of that day (#876): 1986 aligned pairs with 13 base and 2 target rows unplaced, and this label's string was read off a de-DE element whose AX role its own name requires."
            + " Extended on 2026-09-26 to every locale Logic ships by reading the row Apple keys this control keyed `Record#mti` in Apple's own namespace; the strings this label already carried are each one of that row's own values or a tolerance spelling kept beside them, so nothing measured was dropped and nothing was typed. The row is the KEYWORD the containment consumer in AXValueExtractors matches inside a track-header control's description, not the element's whole label: `Rec`, `녹음 활성화` and `레코드 활성화` stay as the readings they were, and Apple's `녹음` is the word inside two of them. Checked offline by Scripts/check-labelsets-are-derived.py."
            + " Since #1020 (2026-09-27) no reader in AXValueExtractors consults it: `isArmed` is read from the record-enable checkbox through `AXLogicProElements.trackArmControl`, the control the arm write verifies, because this keyword's Spanish `Grabar` is not inside Logic's `Activar grabación`. It is kept because observation records and RATCHETS.json name it; removing it is a change of its own.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Record%23mti#value"
    )

    /// Per-track record-enable AXCheckBox description. Verbatim match preserves
    /// the original `desc == "녹음 활성화" || ...` locator semantics.
    static let trackRecordEnableCheckbox = LabelSet(
        canonical: "녹음 활성화",
        variants: ["Record Enable", "Record", "録音を可能にする", "Aufnahme aktivieren", "Activar grabación", "Enregistrement activé", "Abilita registrazione", "Ativar Gravação", "录音启用", "錄音啟用"],
        rationale: "Locates the per-track record-enable AXCheckBox; verbatim description match; read-only locator."
            + " Extended on 2026-09-27 (#1020) to every locale Logic ships by reading the plain `Record Enable` row, not its `#acc` sibling: the two differ only in Japanese, and the ja-JP track-header census of 2026-09-05 read `録音を可能にする`, the plain row's value, where `#acc` has `録音可能`. The ko-KR census of that day read `녹음 활성화`, which both rows carry. Before this the set matched in Korean and English only, so the record-enable checkbox was not found in the other eight languages and every arm through it refused. `Record` stays as the tolerance it was. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Record%20Enable#value"
    )

    static let trackRecordEnableRecording = LabelSet(
        canonical: "Record Enable, recording",
        variants: ["녹음 중 녹음 활성화", "録音中に録音を可能にする", "Aufnahme aktiviert, Aufnahme läuft", "Activar grabación, grabación", "Enregistrement activé, enregistrement", "Abilita registrazione, registrazione in corso", "Ativar Gravação, gravando", "录音启用，正在录音", "錄音啟用, 錄製"],
        rationale: "During recording the audio and instrument track headers expose the Record Enable checkbox under this description. Its AXValue supplies the arm state.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Record%20Enable%2C%20recording#value"
    )

    /// The track header's Input Monitoring checkbox, read into `TrackState.isInputMonitoring` (#1040).
    static let trackInputMonitoringButton = LabelSet(
        canonical: "Input Monitoring",
        variants: ["입력 모니터링", "入力モニタリング", "Input-Monitoring", "Monitorización de entrada", "Monitoring de l’entrée", "Monitoraggio ingresso", "Monitoramento de Entrada", "输入监听", "輸入監聽"],
        rationale: "Identifies the track header's Input Monitoring checkbox by description substring; read-only state extraction (#1040)."
            + " Derived on 2026-09-28 by Scripts/derive_label_variants.py, which chose the row Apple keys this control `Input Monitoring#acc` in Apple's own namespace; the canon marks that row's unit translated in every locale Logic ships."
            + " The plain `Input Monitoring` row is named as well, because the track header's Mute (#291) and Record Enable (#1020) turned out to be described by their plain rows; here the two rows hold the same value in all ten locales, so either lookup is covered."
            + " Read live before this set existed: the en-US track-header census of 2026-09-08 saw `Input Monitoring` on every header, and the ko-KR navigation-free census of 2026-09-05 saw an AXCheckBox described `입력 모니터링` inside each track's AXLayoutItem.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Input%20Monitoring%23acc#value",
        alsoDerivedFrom: ["logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Input%20Monitoring#value"]
    )

    // --- Track-header automation-mode read (WS3 AC2, value-only honesty fix) ---
    //
    // `logic://tracks` previously fabricated `automationMode = .off`. These label
    // sets classify the mode carried on the track-header automation control's
    // description/value. `automationModeContext` GATES the read so unrelated
    // "read"/"write" AX text elsewhere in the header cannot be misread as an
    // automation mode. Read-only classifiers — none gate a State-A success; on
    // no match the caller RETAINS the pre-fix `.off` default. English canonical
    // is the only live-confirmed locale (OQ-1 per #234); Korean variants are
    // best-effort and, when absent, degrade safely to the unchanged `.off`.
    static let automationModeContext = LabelSet(
        canonical: "automation",
        variants: ["오토메이션", "オートメーション", "automatización", "automazione", "automação", "自动化", "自動混音", "Automation"],
        rationale: "Gates the track-header automation-mode read to the automation control; read-only classifier."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/automation#value"
    )
    static let automationModeWrite = LabelSet(
        canonical: "write",
        variants: ["쓰기", "Écriture", "寫入"],
        rationale: "Classifies the track-header automation mode as Write; read-only classifier."
            + " Traditional Chinese also accepts the installed MAToolKit translation in the newer release. Extended on 2026-09-28 to every locale Logic ships by reading the row Apple keys this control keyed `Write` in MAMixer.framework's Localizable.strings, the table whose `automation` row gates this read through automationModeContext; the strings this label already carried are each one of that row's own values or a tolerance spelling kept beside them, so nothing measured was dropped and nothing was typed. `AllTracksToWriteMode.strings 32.title`, the same mode in the All Tracks To Write Mode dialog, reads `Écriture` in French and `寫入` in Traditional Chinese. An outside tester's French strip (Creator Studio 13.0.1, macOS 27.3.1) says `Écriture, automation activée` beside a menu that says Write, where the desktop 13.0.1 says Write in both (#2048), so that row's values are carried as well. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Write#value",
        alsoDerivedFrom: ["logic-canon://nibstrings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FAllTracksToWriteMode.strings/en/32.title#value"]
    )
    static let automationModeTrim = LabelSet(
        canonical: "trim",
        variants: ["다듬기", "トリム", "Trimmen", "Acortar", "Ajuster", "Taglia", "Recortar", "修剪", "裁剪"],
        rationale: "Classifies the automation mode Trim, in the strip's automation menu and its group; read-only classifier."
            + " The menu's Trim item is Logic.framework's Localizable.strings row `Trim`, beside its `Relative`: an outside tester's French Logic 13.0.1 shows `Ajuster` and `Relatif` there while Read, Touch, Latch and Write stay English, which are MAMixer's values in French (#2048). MAMixer, the table of the other modes, has no Trim row. Its ten values are that row's, read from the installed Logic on 2027-01-01; `Trim#mti` holds the same ten. The Korean `트림` this set carried is a whole value nowhere in Logic (Scripts/logic_canon.py locate), so it is gone. The Edit menu's Trim submenu shows the same text, which is why the track-header read keeps its evidence scope. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Trim#value"
    )
    static let automationModeTouch = LabelSet(
        canonical: "touch",
        variants: ["터치", "Toucher"],
        rationale: "Classifies the track-header automation mode as Touch; read-only classifier."
            + " Extended on 2026-09-28 to every locale Logic ships by reading the row Apple keys this control keyed `Touch` in MAMixer.framework's Localizable.strings, the table whose `automation` row gates this read through automationModeContext; the strings this label already carried are each one of that row's own values or a tolerance spelling kept beside them, so nothing measured was dropped and nothing was typed. `AllTracksToWriteMode.strings 30.title`, the same mode in the All Tracks To Write Mode dialog, reads `Toucher` in French and is carried too: Write's French value of that dialog stands on a Creator Studio strip (#2048). Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Touch#value",
        alsoDerivedFrom: ["logic-canon://nibstrings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FAllTracksToWriteMode.strings/en/30.title#value"]
    )
    static let automationModeLatch = LabelSet(
        canonical: "latch",
        variants: ["래치"],
        rationale: "Classifies the track-header automation mode as Latch; read-only classifier."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://nibstrings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FAllTracksToWriteMode.strings/en/31.title#value"
    )
    static let automationModeRead = LabelSet(
        canonical: "read",
        variants: ["읽기", "Lesen"],
        rationale: "Classifies the track-header automation mode as Read; read-only classifier."
            + " Extended on 2026-09-28 to every locale Logic ships by reading the row Apple keys this control keyed `Read` in MAMixer.framework's Localizable.strings, the table whose `automation` row gates this read through automationModeContext; the strings this label already carried are each one of that row's own values or a tolerance spelling kept beside them, so nothing measured was dropped and nothing was typed. `PrefsAutomation.strings 20.title`, the same mode in the Automation settings, reads `Lesen` in German and is carried too (#2048). Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Read#value",
        alsoDerivedFrom: ["logic-canon://nibstrings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FPrefsAutomation.strings/en/20.title#value"]
    )
    static let automationModeOff = LabelSet(
        canonical: "off",
        variants: ["끔", "オフ", "Aus", "Desactivado", "Non", "Non attiva", "Desativado", "关", "關閉"],
        rationale: "Classifies an explicit track-header automation Off token; read-only classifier. Japanese added 2026-09-07 by aligning the en-US and ja-JP navigation-free censuses of 2026-09-05 (#795): 1005 of 1031 rows align as matching blocks, and this label's element was read at the inspector track outline's automation popup."
            + " Extended on 2026-09-28 to every locale Logic ships by reading the row Apple keys this control keyed `Off` in MAMixer.framework's Localizable.strings, the table whose `automation` row gates this read through automationModeContext; the strings this label already carried are each one of that row's own values or a tolerance spelling kept beside them, so nothing measured was dropped and nothing was typed. MAMixer's `MixerSendOff` holds the same ten values. The consumer compares whole tokens, so the two-word Italian value reaches it through its first word, which is also the French value. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Off#value"
    )

    // --- Plugin Setting popup locator (read-only, `.contains`) ---

    static let settingPopupValue = LabelSet(
        canonical: "Default Preset",
        variants: ["기본 프리셋", "デフォルトプリセット", "Standard-Preset", "Preajuste por omisión", "Préréglage par défaut", "Preset di default", "Pré-ajuste Padrão", "默认预置", "預設組"],
        rationale: "The Compressor header AXPopUpButton value in English and Korean matches the Default Preset row in Logic.framework. Use whole shipped values for the other languages. Arbitrary user preset names are outside this evidence.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Default%20Preset#value"
    )

    static func matchesSettingPopupValue(_ value: String) -> Bool {
        #if DEBUG
        LanguageTrace.parses("settingPopupValue", value)
        #endif
        // Preserve only the original case-sensitive substring tolerances.
        return settingPopupValue.labels.contains(value)
            || ["Preset", "프리셋", "Default", "기본"].contains { value.contains($0) }
    }

    // MARK: - Read-only heuristic token bags (Phase 3, issue #60)
    //
    // These back read-only *classifiers* (which AX container is the marker
    // ruler / the transport-control bar). They are scanned with `.contains`
    // semantics over an already-lowercased aggregate string and never gate a
    // State-A success — purely "which region of the tree is this". Centralized
    // here as compatibility-hint token bags so the EN/KO pairs live in one
    // audited place; each preserves its call site's exact token list + order.

    /// Marker ruler keyword fallback (oldest locator path).
    static let markerContainerKeywords = LabelSet(
        canonical: "marker",
        variants: ["마커", "マーカー", "Marcador", "Marqueur", "Marcatore", "标记", "標記"],
        rationale: "Last-resort marker-ruler container classifier; read-only keyword scan."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control, keyed `StrTabBtnLabel` in Apple's own namespace; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/StrTabBtnLabel%7C%7C%7CMarker#value"
    )

    /// The Marker List window is titled `<project> - <Marker List>`, matched by `hasSuffix`, so case and
    /// accents count. The list was typed by hand until 2026-12-25 and wrong in German (Markerliste for
    /// Marker-Liste), Italian, Spanish and Portuguese: markers failed there. Spanish has two rows.
    static let markerListWindowTitle = LabelSet(
        canonical: "Marker List",
        variants: ["마커 목록", "マーカーリスト", "Marker-Liste", "Lista de marcadores", "Lista marcadores", "Liste des marqueurs",
                   "Elenco marcatori", "Lista de Marcadores", "标记列表", "標記列表"],
        rationale: "The part of the Marker List window's title after the project name; read-only window identification.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/StrTabBtnLabel%7C%7C%7CMarker%20List#value",
        alsoDerivedFrom: ["logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Marker%20List#value"]
    )
    static let markerListWindowSuffixes = markerListWindowTitle.labels.map { "- " + $0 }

    /// The description Logic's Marker List cells carry when they have none of their own (the word
    /// for "cell"); skipped by an exact comparison when a cell's content is read.
    static let markerCellPlaceholder = LabelSet(
        canonical: "Cell",
        variants: ["셀", "セル", "Zelle", "Celda", "Cellule", "Cella", "Célula", "单元格", "輸入格"],
        rationale: "Placeholder description of a Marker List cell, skipped when its content is read.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAApplication.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Cell#value"
    )
    static let markerCellPlaceholders = Set(markerCellPlaceholder.labels)

    static let patchBrowserMore = LabelSet(
        canonical: "More", variants: ["추가", "その他", "Mehr", "Más", "Plus", "Altro", "Mais", "更多"],
        rationale: "Identifies the More control when loading a patch through the Browser.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAContentBrowserUI.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/ContentBrowser_MoreMenu_Title#value"
    )
    static let patchBrowserSortBy = LabelSet(
        canonical: "Sort By", variants: ["정렬 기준", "並び順序", "Sortieren nach", "Ordenar por", "Trier par", "Ordina per", "排序方式"],
        rationale: "Identifies the SortBy control when loading a patch through the Browser.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAContentBrowserUI.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/ContentBrowser_MenuAction_SortBy#value"
    )
    static let patchBrowserName = LabelSet(
        canonical: "Name", variants: ["이름", "名前", "Nombre", "Nom", "Nome", "名称", "名稱"],
        rationale: "Identifies the Name control when loading a patch through the Browser.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAContentBrowserUI.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/ContentBrowser_MenuAction_SortByName#value"
    )
    static let patchBrowserRelevance = LabelSet(
        canonical: "Relevance", variants: ["관련도", "関連度", "Häufigkeit", "Relevancia", "Pertinence", "Pertinenza", "Relevância", "相关性", "關聯性"],
        rationale: "Identifies the Relevance control when loading a patch through the Browser.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAContentBrowserUI.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/ContentBrowser_MenuAction_SortByRelevance#value"
    )
    static let patchBrowserAscending = LabelSet(
        canonical: "Ascending", variants: ["오름차순", "昇順", "Aufsteigend", "Ascendente", "Croissant", "Crescente", "升序", "升冪排序"],
        rationale: "Identifies the Ascending control when loading a patch through the Browser.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAContentBrowserUI.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/ContentBrowser_MenuAction_SortAscending#value"
    )
    static let patchBrowserDescending = LabelSet(
        canonical: "Descending", variants: ["내림차순", "降順", "Absteigend", "Descendente", "Décroissant", "Decrescente", "降序", "降冪排序"],
        rationale: "Identifies the Descending control when loading a patch through the Browser.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAContentBrowserUI.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/ContentBrowser_MenuAction_SortDescending#value"
    )
    static let patchBrowserAll = LabelSet(
        canonical: "All", variants: ["모두", "すべて", "Alle", "Todo", "Tout", "Tutto", "Tudo", "全部"],
        rationale: "Identifies the All control when loading a patch through the Browser.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAContentBrowserUI.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/ContentBrowser_NavigationSection_Global#value"
    )
    static let patchBrowserInstruments = LabelSet(
        canonical: "Instruments", variants: ["악기", "音源", "Instrumente", "Instrumentos", "Strumenti", "乐器", "樂器"],
        rationale: "Identifies the Instruments control when loading a patch through the Browser.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAContentBrowserUI.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/ContentBrowser_NavigationSection_Instruments#value"
    )
    static let patchBrowserEffects = LabelSet(
        canonical: "Effects", variants: ["이펙트", "エフェクト", "Effekte", "Efectos", "Effets", "Effetti", "Efeitos", "效果"],
        rationale: "Identifies the Effects control when loading a patch through the Browser.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAContentBrowserUI.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/ContentBrowser_NavigationSection_Effects#value"
    )
    static let patchBrowserLoops = LabelSet(
        canonical: "Loops & One-Shots", variants: ["루프 및 원샷", "ループとワンショット", "Loops und One-Shots", "Loops y one-shots", "Boucles et one shots", "Loop e one-Shot", "Loops e disparos completos", "乐段与单次采样", "循環樂段與單次取樣"],
        rationale: "Identifies the Loops control when loading a patch through the Browser.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAContentBrowserUI.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/ContentBrowser_NavigationSection_Sounds#value"
    )
    static let patchBrowserPresets = LabelSet(
        canonical: "Plug-in Presets", variants: ["플러그인 프리셋", "プラグインプリセット", "Plug-in-Presets", "Preajustes de módulo", "Préréglages de module", "Preset di plugin", "Pré‑ajustes de plug‑ins", "插件预置", "外掛模組預設組"],
        rationale: "Identifies the Presets control when loading a patch through the Browser.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAContentBrowserUI.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/ContentBrowser_NavigationSection_PluginPresets#value"
    )
    static let patchBrowserSearch = LabelSet(
        canonical: "Search", variants: ["검색", "検索", "Suchen", "Buscar", "Recherche", "Cerca", "搜索", "搜尋"],
        rationale: "Identifies the Search control when loading a patch through the Browser.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAContentBrowserUI.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/ContentBrowser_Search_Placeholder#value"
    )
    static let patchBrowserCancel = LabelSet(
        canonical: "Cancel", variants: ["취소", "キャンセル", "Abbrechen", "Cancelar", "Annuler", "Annulla", "取消"],
        rationale: "Identifies the Cancel control when loading a patch through the Browser.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAContentBrowserUI.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/ContentBrowser_MenuAction_Cancel#value"
    )
    static let patchBrowserClear = LabelSet(
        canonical: "Remove All Active Filters", variants: ["모든 활성 필터 제거", "すべてのアクティブなフィルタを削除", "Alle aktiven Filter entfernen", "Eliminar todos los filtros activos", "Supprimer tous les filtres actifs", "Rimuovi tutti i filtri attivi", "Remover Todos os Filtros Ativos", "移除所有活跃的过滤器", "移除所有現用過濾條件"],
        rationale: "Identifies the Clear control when loading a patch through the Browser.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAContentBrowserUI.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/ContentBrowser_ActiveFilters_RemoveAll#value"
    )
    static let patchBrowserSoundLibrary = LabelSet(
        canonical: "Sound Library", variants: ["사운드 라이브러리", "サウンドライブラリ", "Biblioteca de sonidos", "Bibliothèque de sons", "Libreria suoni", "Biblioteca de Sons", "声音资源库", "聲音資料庫"],
        rationale: "Identifies the SoundLibrary control when loading a patch through the Browser.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAContentBrowserUI.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/ContentBrowser_SoundLibrary#value"
    )
    static let patchBrowserAdd = LabelSet(
        canonical: "Add location, collection or smart search", variants: ["위치, 모음 또는 스마트 검색 추가", "場所、コレクション、またはスマート検索を追加", "Ort, Sammlung oder intelligente Suche hinzufügen", "Añadir ubicación, colección o búsqueda inteligente", "Ajouter un emplacement, une collection ou une recherche intelligente", "Aggiungi posizione, raccolta o ricerca intelligente", "Adicionar local, coleção ou busca inteligente", "添加位置、合集或智能搜索", "加入位置、合集或智慧型搜尋"],
        rationale: "Identifies the Add control when loading a patch through the Browser.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAContentBrowserUI.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/AX_ContentBrowser_Sidebar_AddMenu#value"
    )
    static let patchBrowserSetting = LabelSet(
        canonical: "Setting button", variants: ["설정 버튼", "「設定」ボタン", "Taste „Setting“", "Botón Ajuste", "Bouton Réglage ", "“设置”按钮"],
        rationale: "Identifies the Setting control when loading a patch through the Browser.",
        derivedFrom: "logic-canon://quickhelp/QuickHelp/en/INS_007_SettingButton#Title"
    )

    /// View > Browser, the panel that holds the patches since Logic 13.
    static let browserMenuItem = LabelSet(
        canonical: "Browser",
        variants: ["브라우저", "ブラウザ", "Übersicht", "Explorador", "Navigateur", "Navegador", "浏览器", "瀏覽器"],
        rationale: "View menu leaf that shows and hides the Browser. ko pressed on Logic 13.0 (7801), 2026-12-23.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Browser#value"
    )

    /// The same item once Logic has validated its menu, for example after the user opened View: the title then
    /// says what the press will do. Neither direction is trusted; whether the panel is open is read on the panel.
    static let showBrowserMenuItem = LabelSet(
        canonical: "Show Browser",
        variants: ["브라우저 보기", "ブラウザを表示", "Übersicht einblenden", "Mostrar explorador", "Afficher le navigateur",
                   "Mostra browser", "Mostrar Navegador", "显示浏览器", "顯示瀏覽器"],
        rationale: "View > Browser after the menu was opened once, the panel closed. Apple's own row, beside Show Mixer's.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMobileGeneralUI.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Show%20Browser#value"
    )
    static let hideBrowserMenuItem = LabelSet(
        canonical: "Hide Browser",
        variants: ["브라우저 가리기", "ブラウザを非表示", "Übersicht ausblenden", "Ocultar explorador", "Masquer le navigateur",
                   "Nascondi browser", "Ocultar Navegador", "隐藏浏览器", "隱藏瀏覽器"],
        rationale: "View > Browser after the menu was opened once, the panel open. Apple's own row, beside Hide Mixer's.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMobileGeneralUI.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Hide%20Browser#value"
    )

    /// Live Library panel/browser identifier (LibraryAccessor). Preserves the
    /// original `desc == "라이브러리" || desc.lowercased() == "library"` locator
    /// (round-1 #7): a whole-string, case-insensitive, DIACRITIC-SENSITIVE match
    /// — use with `.exactStrict`. Read-only locator; the browser is otherwise
    /// selected structurally, and a wrong match only widens/narrows a fallback.
    /// View > Show Library — COMPOSED, because Apple does not ship this string.
    ///
    /// `Show Library` is in no corpus in any locale, and neither is `\u{B77C}\u{C774}\u{BE0C}\u{B7EC}\u{B9AC} \u{BCF4}\u{AE30}`. Apple ships
    /// `Show %@` and `Hide %@` as TEMPLATES and Logic assembles the item at runtime. Measured on a
    /// running Korean Logic 12.3 on 2026-09-18: the View menu answers
    /// `\u{B77C}\u{C774}\u{BE0C}\u{B7EC}\u{B9AC} \u{AC00}\u{B9AC}\u{AE30}` while the panel is open, and composing the template with the
    /// Library noun reproduces both forms exactly. Regenerate with
    ///
    ///     Scripts/derive_label_variants.py --compose "Show %@" "Library#acc"
    ///
    /// Only the SHOW forms are here. The Hide forms compose just as cleanly and must NOT be in
    /// this set: `clickLibraryMenuItem` presses whatever it matches, so carrying
    /// `\u{B77C}\u{C774}\u{BE0C}\u{B7EC}\u{B9AC} \u{AC00}\u{B9AC}\u{AE30}` would CLOSE a panel the caller asked to open. The bare
    /// `\u{B77C}\u{C774}\u{BE0C}\u{B7EC}\u{B9AC}` is kept as tolerance: it is the panel's own AXDescription, measured live, and a
    /// build that dropped the verb would still be matched.
    ///
    /// No `derivedFrom`: this is not one row's values, it is two rows multiplied. Nothing offline
    /// checks it — `Scripts/check-labelsets-are-derived.py` verifies a row, and a composition has
    /// no row. That gap is #910.
    static let showLibraryMenuItem = LabelSet(
        canonical: "Show Library",
        variants: ["라이브러리 보기", "ライブラリを表示", "Bibliothek einblenden", "Mostrar Biblioteca", "Afficher Bibliothèque", "Mostra libreria", "显示资源库", "顯示「資料庫」", "라이브러리"],
        rationale: "Logic exposes View menu items as localized AX titles without stable "
            + "identifiers. Composed from Apple's `Show %@` template and the Library noun, which is "
            + "why it reaches ten languages while the string itself exists in none."
    )

    static let libraryPanelLabel = LabelSet(
        canonical: "library",
        variants: ["라이브러리", "ライブラリ", "Bibliothek", "Biblioteca", "Bibliothèque", "libreria", "资源库", "資料庫"],
        rationale: "Identifies the Library panel/browser by whole-string description; read-only locator (structural fallback exists)."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control, keyed `#acc` in Apple's own namespace; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Library%23acc#value"
    )

    /// Control-bar / transport container metadata tokens (id/title/desc scan).
    static let transportContainerMetadata = LabelSet(
        canonical: "transport",
        variants: ["control bar", "컨트롤 막대", "コントロールバー", "Steuerungsleiste", "Barra de controles", "Barre des commandes", "Barra di controllo", "控制条", "控制列"],
        rationale: "Classifies the transport/control-bar container by metadata substring; read-only."
            + " Extended on 2026-09-26 to every locale Logic ships by reading the row Apple keys this control keyed `StrTabBtnLabel|||Control Bar`, the row controlBarGroupLabel cites for the same description; the strings this label already carried are each one of that row's own values or a tolerance spelling kept beside them, so nothing measured was dropped and nothing was typed. Not `Control Bar#acc`, which Scripts/derive_label_variants.py names for this set: #979 read a Portuguese Logic live and its control bar is described `Barra de Controles`, the value of `StrTabBtnLabel|||Control Bar`, where `Control Bar#acc` says `Barra de Controle`. Portuguese adds no member of its own because that value equals the Spanish one ignoring case, which is how the consumer matches. `transport` stays as the tolerance it was. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/StrTabBtnLabel%7C%7C%7CControl%20Bar#value"
    )

    /// Read-only container evidence for the three remaining transport-button families.
    /// Play, Record, Cycle and Metronome reuse their existing authorities at the consumer.
    static let transportStopControl = LabelSet(
        canonical: "stop",
        variants: ["정지", "停止", "Stoppen", "Detener", "Interrompi", "Para"],
        rationale: "Identifies the Stop family for read-only transport-container classification. Values read from Logic 12.3 (6674) StrTransportBtns|||Stop; the existing lowercase English containment tolerance is retained. Static derivation is not runtime qualification.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/StrTransportBtns%7C%7C%7CStop#value"
    )
    static let transportRewindControl = LabelSet(
        canonical: "rewind",
        variants: ["되감기", "早戻し", "Zurückspulen", "Retroceder", "Rembobinage", "Indietro", "Retrocede", "倒回", "倒轉"],
        rationale: "Identifies the Rewind family for read-only transport-container classification. Values read from Logic 12.3 (6674) StrTransportBtns|||Rewind; the existing lowercase English containment tolerance is retained. Static derivation is not runtime qualification.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/StrTransportBtns%7C%7C%7CRewind#value"
    )
    static let transportForwardControl = LabelSet(
        canonical: "forward",
        variants: ["앞으로", "早送り", "Vorspulen", "Adelante", "Avance", "Avanti", "Avança", "前进", "往前"],
        rationale: "Identifies the Forward family for read-only transport-container classification. Values read from Logic 12.3 (6674) StrTransportBtns|||Forward; the existing lowercase English containment tolerance is retained. Static derivation is not runtime qualification.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/StrTransportBtns%7C%7C%7CForward#value"
    )

    /// Labels that carry a transport keyword without being a transport control.
    ///
    /// Transport control authorities match with `contains`, which is required: Korean and
    /// Japanese labels have no word boundaries, so `재생헤드` can only be reached by substring. The
    /// cost is that short generic words match unrelated controls, and two of them put the ARRANGE
    /// AREA into `looksLikeTransportContainer` — measured 2026-08-21, Logic 12.3:
    ///
    ///     "play" ⊂ "Catch Playhead"                 "loop" ⊂ "Show/Hide Live Loops Grid"
    ///
    /// Those two alone gave the track area the two distinct keywords the rule needs, so
    /// `getTransportBar`'s scan had four survivors where it should have had two.
    ///
    /// Measured in BOTH shipped locales by running the same window under `AppleLanguages -array en`
    /// and `-array ko`, because the Korean forms are not translations of the English ones:
    ///
    ///     Catch Playhead              재생헤드 캐치
    ///     Playhead Position           재생헤드 위치
    ///     Playhead thumb              재생헤드 썸네일
    ///     Loop Browser                루프 브라우저
    ///     Show/Hide Live Loops Grid   Live Loop 그리드 보기/가리기   ← keeps the ENGLISH "Loop"
    ///     Session Player              Session Player                ← untranslated, keeps "play"
    ///
    /// The last two are why this is a measured table and not a translation: a guard written only in
    /// Korean would miss labels that stay English inside a Korean UI, and a guard written only in
    /// English would miss `재생헤드 캐치`. Both halves were read off a live window.
    ///
    /// The additional locale members below come from the six named shipped rows, not a native
    /// qualification campaign. The original EN/KO spellings remain compatibility tolerances.
    /// English value: Playhead thumb
    /// English value: Loop Browser
    /// English value: Session Player
    /// English value: Show/Hide Live Loops Grid
    /// English value: Live Loops Grid
    static let transportKeywordFalseFriends = LabelSet(
        canonical: "catch playhead",
        variants: ["playhead position", "playhead thumb", "loop browser", "session player",
                   "show/hide live loops grid", "live loops grid",
                   "재생헤드 캐치", "재생헤드 위치", "재생헤드 썸네일", "루프 브라우저",
                   "live loop 그리드 보기/가리기",
                   "Abspielposition folgen", "Seguir cursor al reproducir", "Capturer la tête de lecture",
                   "Segui testina di riproduzione", "再生ヘッドをキャッチします", "Seguir o cursor de reprodução",
                   "跟随播放头", "抓取播放磁頭", "Symbol der Abspielposition", "Cuadro de cursor de reproducción",
                   "Barre de défilement de la tête de lecture", "Testina di riproduzione", "再生ヘッドのつまみ",
                   "Miniatura do cursor de reprodução", "播放头缩略图", "播放磁頭指標", "Loop-Übersicht",
                   "Explorador de loops", "Navigateur de boucles", "Browser Loop", "ループブラウザ",
                   "Navegador de Loops", "循环浏览器", "循環樂段瀏覽器", "Session Player", "伴奏乐手",
                   "Live Loops-Raster ein-/ausblenden", "Mostrar/ocultar parrilla de Live Loops",
                   "Afficher/Masquer la grille des Live Loops", "Mostra/nascondi griglia Live Loops",
                   "Live Loopsグリッドを表示/非表示", "Live Loop 그리드 보기/가리기",
                   "Mostrar/Ocultar Grade de Live Loops", "显示/隐藏实时循环乐段网格", "顯示/隱藏即時循環樂段格線",
                   "Live Loops-Raster", "Parrilla de Live Loops", "Grille des Live Loops", "Griglia Live Loops",
                   "Live Loopsグリッド", "Live Loop 그리드", "Grade de Live Loops", "实时循环乐段网格", "即時循環樂段格線"],
        rationale: "Negative guard: labels carrying a transport keyword that are not transport "
            + "controls. Original EN/KO members were measured on Logic 12.3; additional members are the shipped values of the six own-control rows below. Playhead Position remains a compatibility member and is independently excluded through playheadPositionGroupLabel. Containment tolerances remain; no additional native locale qualification is claimed.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Catch%20Playhead#value",
        alsoDerivedFrom: [
            "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Playhead%20thumb#value",
            "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Loop%20Browser%23acc#value",
            "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Session%20Player#value",
            "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Show%2FHide%20Live%20Loops%20Grid#value",
            "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Live%20Loops%20Grid#value"
        ]
    )

    // MARK: - Read-only classifier token bags (Phase 4, issue #60)
    //
    // Mixer / inspector / channel-strip / plugin-slot classifiers (surface #3)
    // and region / track-content / track-type classifiers (surface #5). All back
    // read-only predicates/locators — they decide "what kind of element/region is
    // this", never gate a State-A success. Each preserves its call site's EXACT
    // token list, source order, and match semantics (`.containsAny` for the
    // `text.contains(token)` || chains over an already-lowercased aggregate;
    // `.labels.contains(normalized)` for the normalized `==` predicates). Write
    // paths, AppleScript menu literals, and the region-bar regex are deliberately
    // NOT centralized here (separate, behavior-changing migrations).

    /// Inspector-context marker — prunes inspector ancestors from mixer scans.
    static let mixerInspectorContext = LabelSet(
        canonical: "inspector",
        variants: ["인스펙터", "インスペクタ", "Informationen", "Inspecteur", "Inspetor", "检查器", "檢閱器"],
        rationale: "Marks an inspector ancestor so mixer-area detection skips it; read-only classifier."
            + " Extended on 2026-09-16 to every locale Logic ships from the `Inspector#acc` row. Re-derived on 2026-09-25 (#979) from `StrViewBtns|||Inspector`: read live in all ten locales, the Inspector's description equals this row in each, while `Inspector#acc` is lowercase in Italian (`inspector` against the `Inspector` Logic shows). The plain `Inspector` row carries the same ten values; it is not cited because the plain-key namespace was refuted for these areas in the same run, by a German Library described `Bibliothek` where the plain `Library` row says `Mediathek` (docs/observations/2026-09-25-979-<locale>-main-window-areas-by-row.json). Matching ignores case, so no Italian match changes. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/StrViewBtns%7C%7C%7CInspector#value"
    )

    /// Mixer container id/desc/title exact match (normalized lowercase equality).
    static let mixerNamedElement = LabelSet(
        canonical: "mixer",
        variants: ["믹서", "ミキサー", "Mezclador", "Table de mixage", "混音器"],
        rationale: "Identifies the mixer container by exact normalized name; read-only classifier."
            + " Extended on 2026-09-16 to every locale Logic ships from the `Mixer#acc` row. Re-derived on 2026-09-25 (#979) from `StrTabBtnLabel|||Mixer`: read live in all ten locales, the Mixer's description equals this row in each, while `Mixer#acc` is lowercase in Italian (`mixer` against the `Mixer` Logic shows). The plain `Mixer` and `StrViewBtns|||Mixer` rows carry the same ten values, so the Mixer's own readings cannot choose between the three; the namespace chooses. In the same run every main-window area with a `StrTabBtnLabel` row (Tracks, Control Bar, Library, Mixer) equalled that row in all ten locales, the `#acc` namespace was refuted by spelling in Portuguese (`Barra de Controles`, not `Barra de Controle`), and the plain-key namespace in German (`Bibliothek`, not `Mediathek`) (docs/observations/2026-09-25-979-<locale>-main-window-areas-by-row.json). Matching ignores case, so no Italian match changes. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/StrTabBtnLabel%7C%7C%7CMixer#value"
    )

    static let controlBarMixerToggle = LabelSet(
        canonical: "Mixer",
        variants: ["믹서", "ミキサー", "Mezclador", "Table de mixage", "混音器"],
        rationale: "Discovers the unique Control Bar Mixer checkbox from its own view-button row. Native ownership, observed boolean direction, complete membership and transport checks remain required; static aliases do not qualify navigation in every locale.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/StrViewBtns%7C%7C%7CMixer#value"
    )

    static let mixerCreateAuxiliaryChannelStrip = LabelSet(
        canonical: "Create New Auxiliary Channel Strip",
        variants: ["새로운 보조 채널 스트립 생성", "新規オグジュアリーチャンネルストリップを作成",
                   "Neuen Aux-Channel-Strip erzeugen", "Crear nuevo canal auxiliar",
                   "Créer une tranche de console auxiliaire", "Crea nuova channel strip ausiliaria",
                   "Criar Novo Canal Auxiliar", "创建新的辅助通道条", "製作新的輔助聲道控制排"],
        rationale: "The bounded owned auxiliary lifecycle's unique Mixer Options creator leaf. Values are derived from the installed Logic.framework row. English and Korean menu discovery does not qualify native CF custody, settlement, defaults or inverse behavior in any locale.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Create%20New%20Auxiliary%20Channel%20Strip#value"
    )

    static let mixerAppendTracksForSelectedStrips = LabelSet(
        canonical: "Create Tracks for Selected Channel Strips",
        variants: ["선택한 채널 스트립에 대해 트랙 생성", "Spuren für ausgewählte Channel-Strips erzeugen",
                   "Crear pistas para canales seleccionados", "Créer des pistes pour les tranches de console sélectionnées",
                   "Crea tracce per le channel strip selezionate", "選択したチャンネルストリップのトラックを作成",
                   "Criar Pistas dos Canais Selecionados", "为选定的通道条创建轨道", "為所選的聲道控制排製作音軌"],
        rationale: "The creation-owned Aux's explicit Options Track action. Values are this installed Logic.framework row's own values; labels do not grant object ownership or all-locale native qualification.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Create%20Tracks%20for%20Selected%20Channel%20Strips#value"
    )

    static let mixerGroupPopup = LabelSet(
        canonical: "group",
        variants: ["그룹", "グループ", "Gruppe", "grupo", "groupe", "gruppo", "组", "群組"],
        rationale: "Identifies the group by whole description in the measured Mixer child order when the strip publishes no Quick Help.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/group#value"
    )

    static let mixerSendButton = LabelSet(
        canonical: "send button",
        variants: ["보내기 버튼", "センドボタン", "Taste „Send“", "botón Enviar", "bouton envoyer", "pulsante invia", "botão send", "发送按钮", "傳送按鈕"],
        rationale: "Identifies the send button by whole description in the measured Mixer child order when the strip publishes no Quick Help.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/send%20button#value"
    )

    static let mixerMIDISlot = LabelSet(
        canonical: "MIDI plug-in",
        variants: ["MIDI 플러그인", "MIDIプラグイン", "MIDI-Plug-in", "Módulo MIDI", "Module MIDI", "Plugin MIDI", "Plug-in de MIDI", "MIDI 插件", "MIDI 外掛模組"],
        rationale: "Identifies the MIDI plug-in by whole description in the measured Mixer child order when the strip publishes no Quick Help.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/MIDI%20plug-in#value"
    )

    static let mixerInsertBar = LabelSet(
        canonical: "insert bar",
        variants: ["마디 삽입", "挿入バー", "Takt einfügen", "insertar compás", "insérer une barre", "barra di inserimento", "inserir barra", "插入栏", "插入小節"],
        rationale: "Identifies the insert bar by whole description in the measured Mixer child order when the strip publishes no Quick Help.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAGUI.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/insert%20bar#value"
    )

    static let mixerMasteringAssistant = LabelSet(
        canonical: "mastering assistant",
        variants: ["Mastering-Assistent", "mastering assistant", "assistant de mastérisation", "assistente di masterizzazione", "母帶後製輔助程式"],
        rationale: "Identifies the mastering assistant by whole description in the measured Mixer child order when the strip publishes no Quick Help.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/mastering%20assistant#value"
    )

    static let mixerSendKnob = LabelSet(
        canonical: "send knob",
        variants: ["센드 노브", "センドノブ", "Drehregler „Send“", "potenciómetro Send", "potentiomètre envoyer", "manopola invia", "botão send", "发送旋钮", "傳送旋鈕"],
        rationale: "Identifies the send knob by whole description in the measured Mixer child order when the strip publishes no Quick Help.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/send%20knob#value"
    )

    static let mixerLibraryIndicator = LabelSet(
        canonical: "library indicator",
        variants: ["라이브러리 표시기", "ライブラリインジケータ", "Anzeige für Bibliothek", "indicador de biblioteca", "indicateur de bibliothèque", "indicatore libreria", "资源库指示器", "資料庫指示器"],
        rationale: "Identifies the library indicator by whole description in the measured Mixer child order when the strip publishes no Quick Help.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/library%20indicator#value"
    )

    static let mixerBounceButton = LabelSet(
        canonical: "bounce",
        variants: ["바운스", "バウンス", "Bouncen", "renderizar", "并轨", "併軌"],
        rationale: "Identifies the bounce by whole description in the measured Mixer child order when the strip publishes no Quick Help.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/bounce#value"
    )

    static let mixerAssignKnob = LabelSet(
        canonical: "midi assign knob",
        variants: ["MIDI 할당 노브", "MIDI割り当てノブ", "Taste „MIDI zuweisen“", "potenciómetro de asignación midi", "potentiomètre d’assignation midi", "manopola assegnazione midi", "botão atribuir midi", "midi 分配旋钮", "midi 指定旋鈕"],
        rationale: "Identifies the midi assign knob by whole description in the measured Mixer child order when the strip publishes no Quick Help.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/midi%20assign%20knob#value"
    )

    static let mixerComponentsMenu = LabelSet(
        canonical: "Channel Strip Components",
        variants: ["채널 스트립 구성요소", "チャンネルストリップのコンポーネント", "Channel-Strip-Komponenten", "Componentes de canal", "Composants de tranche de console", "Componenti della channel strip", "Componentes do Canal", "通道条组件", "聲道控制排組件"],
        rationale: "Identifies the component submenu in the Mixer’s own View menu for the strip visibility probe.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Channel%20Strip%20Components#value"
    )

    static let mixerChannelModeControl = LabelSet(
        canonical: "channel mode",
        variants: ["채널 모드", "チャンネルモード", "Kanalmodus", "modo de canal", "mode canal",
                   "modalità canale", "modo do canal", "通道模式", "聲道模式"],
        rationale: "Identifies the channel-mode AXButton whose raw String AXValue describes the format, not an ordinal or a guessed checkbox value. EN/KO raw control shape was read; variants come from this MAMixer row and are not all-locale lifecycle qualification.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/channel%20mode#value"
    )

    static let mixerGainReductionMeterControl = LabelSet(
        canonical: "gain reduction meter",
        variants: ["게인 축소 측정기", "ゲインリダクションメーター", "Pegelreduktionsmesser",
                   "medidor de reducción de ganancia", "mesure de la réduction du gain",
                   "misuratore riduzione guadagno", "medidor de redução de ganho",
                   "增益降低指示器", "增益減弱測量計"],
        rationale: "Identifies the gain-reduction AXButton for strict raw default-state reading. EN/KO raw control shape was read; variants are the installed MAMixer row's values, not native lifecycle or plug-in absence qualification.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/gain%20reduction%20meter#value"
    )

    static let mixerPeakLevelMeter = LabelSet(
        canonical: "peak level meter",
        variants: ["피크 레벨 측정기", "ピークレベルメーター", "Spitzenpegelmesser", "medidor de nivel pico",
                   "affichage du niveau de crête", "misuratore livello di picco", "medidor de nível de pico",
                   "峰值电平指示器", "峰值音量計"],
        rationale: "The strip button whose value moves with the signal, left out when a strip is compared with an earlier reading of itself (#967). Values are the installed MAMixer row's.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/peak%20level%20meter#value"
    )

    static let sideChainPopupHelp = LabelSet(
        canonical: "Side Chain pop-up menu",
        variants: ["사이드 체인 팝업 메뉴", "「サイドチェーン」ポップアップメニュー", "Einblendmenü „Side Chain“",
                   "Menú desplegable “Cadena lateral”", "Menu local Side Chain", "“侧链”弹出式菜单"],
        rationale: "Finds the Side Chain pop-up in a plug-in window's header by the first sentence of its help (#291 R4); it, pt and zh_TW keep the English title.",
        derivedFrom: "logic-canon://quickhelp/QuickHelp/en/PIW_009_SidechainMenu#Title"
    )

    // Mixer-own toolbar descriptions, matched only inside the retained strip area's owner.
    // EN native roles/descriptions: Docs/tickets/issue-234/axdump234.out:19-40.
    // KO descriptions were read on the bound 12.3 Mixer on 2026-10-06. Remaining members
    // are the installed Logic.framework rows' values, not ten-locale native qualification.
    static let mixerPresentationSingle = LabelSet(
        canonical: "Single", variants: ["단일", "シングル", "Einzeln", "Sencillo", "Simple", "Singolo", "Individual", "单个", "獨奏"],
        rationale: "The Single mode radio button in the Mixer-own toolbar; read-only presentation witness.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Single#value"
    )
    static let mixerPresentationTracks = LabelSet(
        canonical: "Tracks", variants: ["트랙", "トラック", "Spuren", "Pistas", "Pistes", "Tracce", "轨道", "音軌"],
        rationale: "The Tracks mode radio button in the Mixer-own toolbar; not the Tracks main-window area.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Tracks#value"
    )
    static let mixerPresentationAll = LabelSet(
        canonical: "All", variants: ["모두", "すべて", "Alle", "Todo", "Tout", "Tutto", "Tudo", "全部"],
        rationale: "The All mode radio button in the Mixer-own toolbar; does not itself prove whole population coverage.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/All#value"
    )
    static let mixerTypeFilterAudio = LabelSet(
        canonical: "Audio", variants: ["오디오", "オーディオ", "Áudio", "音频", "音訊"],
        rationale: "Mixer-own type-filter checkbox description, not an input or instrument slot.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Audio#value"
    )
    static let mixerScrollToMenuItem = LabelSet(
        canonical: "Scroll To",
        variants: ["다음으로 스크롤", "スクロール", "Scrollen zu", "Desplazar vista a", "Glisser vers", "Scorri fino a", "Rolar para", "滚动到", "捲動到"],
        rationale: "The Scroll To submenu under the retained Mixer's own View button; it grants viewport navigation, not channel or routing authority.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Scroll%20To#value"
    )
    static let mixerScrollToOutputsMenuItem = LabelSet(
        canonical: "Outputs",
        variants: ["출력", "出力", "Salidas", "Sorties", "Uscite", "Saídas", "输出", "輸出"],
        rationale: "The Outputs leaf under the retained Mixer's own Scroll To submenu, distinct from the singular Output type filter.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Outputs#value"
    )
    static let mixerTypeFilterInstrument = LabelSet(
        canonical: "Inst", variants: ["악기", "Inst.", "Instr", "Strum.", "Instrumento", "乐器", "樂器"],
        rationale: "Mixer-own instrument type-filter checkbox description.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Inst#value"
    )
    static let mixerSoftwareInstrument = LabelSet(
        canonical: "Software Instrument",
        variants: ["Software-Instrument", "ソフトウェア音源", "软件乐器", "Instrumento software",
                   "Strumento software", "소프트웨어 악기", "軟體樂器", "Instrument logiciel", "Instrumento de Software"],
        rationale: "Long instrument kind preceding a strip number in the Mixer.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Software%20Instrument#value"
    )
    /// #1688: the AX description Logic gives a channel strip's Type and Number Label. It is
    /// localized (ko reads 레이블), so it is Apple's MAMixer `label` row, never an English literal.
    static let mixerStripTypeNumberLabel = LabelSet(
        canonical: "label",
        variants: ["레이블", "ラベル", "Etikett", "etiqueta", "étiquette", "etichetta", "标签", "標籤"],
        rationale: "Identifies a channel strip's Type and Number Label by its own AX description, read off Apple's MAMixer.framework Localizable.strings `label` row for every locale Logic ships; ko-KR 레이블 matches the live control on Logic 13.0 (7801). Without it no strip yields type evidence. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/label#value"
    )
    static let mixerTypeFilterAux = LabelSet(
        canonical: "Aux", variants: ["Aux.", "辅助"],
        rationale: "Mixer-own auxiliary type-filter checkbox description.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Aux#value"
    )
    static let mixerTypeFilterBus = LabelSet(
        canonical: "Bus", variants: ["버스", "バス", "总线", "匯流排"],
        rationale: "Mixer-own bus type-filter description; Logic's Korean row is 버스, unlike the MAMixer Bus row.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Bus#value"
    )
    static let mixerTypeFilterInput = LabelSet(
        canonical: "Input", variants: ["입력", "入力", "Eingang", "Entrada", "Entrée", "Ingresso", "输入", "輸入"],
        rationale: "Mixer Input filter checkbox description from the channel type selector.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Input#value"
    )
    static let mixerTypeFilterOutput = LabelSet(
        canonical: "Output", variants: ["출력", "出力", "Ausgang", "Salida", "Sortie", "Uscita", "Saída", "输出", "輸出"],
        rationale: "Mixer Output filter checkbox description from the channel type selector.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Output#value"
    )
    static let mixerTypeFilterMasterVCA = LabelSet(
        canonical: "Master/VCA", variants: ["마스터/VCA", "マスター/VCA", "Maestro/VCA", "Maître/VCA", "主轨道/VCA", "主聲道/VCA"],
        rationale: "Mixer-own combined master/VCA type-filter checkbox description.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Master%2FVCA#value"
    )
    static let mixerTypeFilterMIDI = LabelSet(
        canonical: "MIDI", variants: [],
        rationale: "Mixer-own MIDI type-filter checkbox description; this row is MIDI in all installed locales.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/MIDI#value"
    )

    /// Slider type hints (mutually exclusive groups in `sliderText`).
    static let sliderSendHint = LabelSet(
        canonical: "send",
        variants: ["센드", "Send Level knob", "센드 레벨 노브", "センドレベルノブ", "Send-Drehregler",
                   "Botón “Nivel de envío”", "Potentiomètre Niveau d’envoi\u{00A0}", "“发送电平”旋钮"],
        rationale: "Classifies a slider as a send control; read-only."
            + " Derived from the send knob's own QuickHelp Title, whose prefix appears in archived"
            + " EN/KO AXHelp (2026-09-27-send-slot-strip-dumps-ko-KR-en-US.json). The original"
            + " send/센드 fragments and contains semantics remain. French's installed trailing"
            + " NBSP is preserved in the variant; the existing LabelSet.labels getter trims it."
            + " Italian, Portuguese and Traditional Chinese ship the English QuickHelp file;"
            + " these values are not newly measured localized AX readings.",
        derivedFrom: "logic-canon://quickhelp/QuickHelp/en/INS_011_SendLevelKnob#Title"
    )
    /// English value: Vertical Zoom
    static let sliderZoomHint = LabelSet(
        canonical: "zoom",
        variants: ["확대", "Horizontal Zoom", "Vertical Zoom", "Horizontal-Zoom", "Vertikal-Zoom",
                   "Zoom horizontal", "Zoom vertical", "Zoom orizzontale", "Zoom verticale",
                   "横方向にズーム", "縦方向にズーム", "수평 확대/축소", "수직 확대/축소",
                   "水平缩放", "垂直缩放", "水平縮放", "垂直縮放"],
        rationale: "Negative exclusion of own horizontal/vertical zoom sliders from volume/pan selection. Composes the two Logic own-slider rows, corroborated by archived own AXSlider description/help (the horizontal row also names horizontalZoomSlider). The original zoom/확대 containment fragments remain. Score Settings Enlarged is an unrelated checkbox title, not this authority; no additional native qualification is claimed.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Horizontal%20Zoom#value",
        alsoDerivedFrom: ["logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Vertical%20Zoom#value"]
    )
    static let sliderVolumeHint = LabelSet(
        canonical: "volume",
        variants: ["fader", "볼륨", "ボリューム", "Volumen", "音量", "volume fader", "볼륨 페이더", "ボリュームフェーダー", "Lautstärkeregler", "fader de volumen", "curseur de volume", "cursore volume", "fader de volume", "音量推子"],
        rationale: "Classifies a slider as a volume fader; read-only. Japanese added 2026-09-07 by aligning the en-US and ja-JP navigation-free censuses of 2026-09-05 (#795): 1005 of 1031 rows align as matching blocks, and this label's element was read at the track area's volume slider."
            + " Extended on 2026-09-26 to every locale Logic ships by reading the row Apple keys this control keyed `Volume#acc` in Apple's own namespace; the strings this label already carried are each one of that row's own values or a tolerance spelling kept beside them, so nothing measured was dropped and nothing was typed. `fader` stays as the tolerance it was. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Volume%23acc#value",
        // The Mixer names its fader by a row of its own. German has no word in common with the one above:
        // no strip had a volume fader there (de-DE, 2026-12-25).
        alsoDerivedFrom: ["logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/volume%20fader#value"]
    )
    static let sliderPanHint = LabelSet(
        canonical: "pan",
        variants: ["panning", "패닝", "밸런스", "パン", "声像", "相位", "聲像", "Balance", "panorámica"],
        rationale: "Classifies a slider as a pan control; read-only. Japanese added 2026-09-07 by aligning the en-US and ja-JP navigation-free censuses of 2026-09-05 (#795): 1005 of 1031 rows align as matching blocks, and this label's element was read at the inspector strip's pan slider."
            + " Extended on 2026-09-26 to every locale Logic ships by reading the row Apple keys this control keyed `Pan#par` in Apple's own namespace; the strings this label already carried are each one of that row's own values or a tolerance spelling kept beside them, so nothing measured was dropped and nothing was typed. `패닝` and `밸런스` stay as the readings they were. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Pan%23par#value",
        alsoDerivedFrom: ["logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/pan#value"]
    )

    /// The insert slot's BYPASS toggle -- the child `AXCheckBox` of an occupied slot's `AXGroup`.
    ///
    /// Not the same row as the plug-in editor's bypass (`pluginEditorBypassControl`). Measured
    /// 2026-09-25 on Logic 12.3 (6674) by reading the raw `AXDescription` of both toggles on one
    /// Compressor insert: ko-KR `바이패스` and `바이패스`, de-DE `Umgehen` here and `Bypass` in the
    /// editor, fr-FR `inactif` and `inactif`. The slot's siblings read `geöffnet`/`ouvrir` and
    /// `Liste`/`liste`, which are MAGUI's `open` and `list` -- the rows `pluginSlotOpenControl` and
    /// `pluginSlotListControl` already cite -- and French rules out Logic.framework's `Bypass`,
    /// whose French is `Ignorer`. So this is MAGUI's `bypass`. Those three chose the row; #977 then
    /// read the toggle in all ten locales, and every reading is that row's value.
    static let pluginBypassControl = LabelSet(
        canonical: "bypass",
        variants: ["바이패스", "バイパス", "Umgehen", "desactivar", "inactif", "ignora", "旁通", "略過"],
        rationale: "Locates an insert slot's bypass toggle; read-only locator (structural fallback exists). Read live 2026-09-25 at a Compressor insert slot in all ten locales, each the same row's value (docs/observations/2026-09-25-977-<locale>-insert-slot-bypass-and-open.json, #977). Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAGUI.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/bypass#value"
    )

    /// The plug-in EDITOR window's bypass toggle -- a direct child of the editor's `AXDialog`.
    ///
    /// This label is what tells an open editor from a blocking modal (`isPluginEditorWindow`,
    /// #234/#381) and what `pluginEditorWindows` selects on, and neither has a structural fallback.
    /// Measured 2026-09-25 (see `pluginBypassControl`): de-DE `Bypass`, fr-FR `inactif`, ko-KR
    /// `바이패스`. The header's other toggles read lowercase `vergleichen` (de) and `lien`/`comparer`
    /// (fr); only MAToolKit's lowercase `compare`/`link` rows hold those strings, so the header --
    /// and its bypass -- is MAToolKit's. MAToolKitHighLevel carries a `bypass` row with the same ten
    /// values, so the choice between the two changes no member. German `Bypass` and Portuguese
    /// `bypass` are the canonical under the case-insensitive match and are not repeated. #977 then
    /// read this toggle in all ten locales, and every reading is that row's value.
    static let pluginEditorBypassControl = LabelSet(
        canonical: "bypass",
        variants: ["바이패스", "バイパス", "desactivar", "inactif", "ignora", "旁通", "略過"],
        rationale: "Identifies a plug-in editor window by its bypass toggle, which is what keeps an open editor from reading as a blocking modal. Read live 2026-09-25 in all ten locales, each the same row's value (docs/observations/2026-09-25-977-<locale>-plugin-editor-is-not-a-blocking-modal.json, #977). Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAToolKit.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/bypass#value"
    )

    /// The insert slot's OPEN control, ranked ahead of its list control.
    ///
    /// Measured 2026-09-18 on a running Logic 12.3 ko-KR: the occupied ChromaVerb insert slot
    /// exposes `AXButton` with AXDescription `열기`, and its sibling `목록` carries the
    /// menu-opening action instead. The row named here is MAGUI's lowercase `open`, not either
    /// `Open` row, because its Japanese is `開く` -- the string #795's ja-JP census read at an
    /// insert slot's open button -- while the `Open` rows carry `オープン`.
    static let pluginSlotOpenControl = LabelSet(
        canonical: "open",
        variants: ["열기", "開く", "geöffnet", "abrir", "ouvrir", "apri", "打开", "打開"],
        rationale: "Ranks an insert slot's open control first. Korean read live 2026-09-18 at an occupied insert slot; the other nine are the same row's values. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAGUI.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/open#value"
    )

    /// The insert slot's LIST control, ranked behind the open control.
    ///
    /// Not observed at an insert slot on 2026-09-18: the `목록` buttons that Korean Logic exposes
    /// under each plugin AXGroup all carry the menu-opening action and are filtered out before
    /// ranking, and the only other `목록` button sits under the automation group. The row is
    /// named anyway -- the string the product matches is one of its values -- but this is a
    /// derivation, not a reading.
    static let pluginSlotListControl = LabelSet(
        canonical: "list",
        variants: ["목록", "リスト", "Liste", "lista", "elenco", "列表", "liste"],
        rationale: "Ranks an insert slot's list control behind its open control. Derived from Apple's own row; no live reading at an insert slot exists. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAGUI.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/list#value"
    )

    /// The item at the top of an OCCUPIED insert slot's plug-in menu that empties the slot (#1618).
    static let pluginSlotNoPluginMenuItem = LabelSet(
        canonical: "No Plug-in",
        variants: ["플러그인 없음", "プラグインなし", "Kein Plug-in", "Ningún módulo", "Aucun module",
                   "Nessun plugin", "Nenhum Plug-in", "没有插件", "沒有外掛模組"],
        rationale: "Empties an occupied insert slot from its own plug-in menu (remove_plugin, #1618). "
            + "Derived from Apple's own row in every locale Logic ships.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/No%20Plug-in#value"
    )

    /// The word for a menu, as it appears INSIDE an AX action name.
    ///
    /// Logic localizes its custom action names. Measured 2026-09-18 on Logic 12.3 ko-KR: every
    /// plugin-slot list button and every `오디오 플러그인` insert button carries the action
    /// `Name:Legacy 플러그인으로 플러그인 메뉴 열기`, which is character-for-character the ko value
    /// of `Open plug-in menu with legacy plug-ins` in MAMixer -- 136 buttons carried it. The check
    /// this set replaces looked for `menu` or `메뉴`, which reached five locales rather than two,
    /// because the French, Italian and Portuguese renderings of that sentence happen to contain a
    /// lowercase `menu`. It reached NOTHING in ja, de, es, zh-CN or zh-TW, where a menu-opening
    /// button was not recognized as one and was ranked as an editor control. Every one of the
    /// sentence's ten values contains its own locale's value of this row, so matching here
    /// recognizes the action in every language Logic ships.
    static let menuActionNameFragment = LabelSet(
        canonical: "Menu",
        variants: ["메뉴", "メニュー", "Menü", "Menú", "菜单", "選單"],
        rationale: "Recognizes a menu-opening AX action name. Korean read live 2026-09-18; the other nine are the same row's values, each of which is a substring of that locale's `Open plug-in menu with legacy plug-ins`. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAWorkspace.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Menu#value"
    )

    /// Controls/editor switching is deliberately keyed from AXDescription:
    /// live Compressor evidence on 2026-09-02 showed the `AXMenuButton`
    /// description is the localized View label, while AXTitle is the most
    /// recently selected view *or zoom* menu item and is not a view readback.
    ///
    /// The description is the value of MAToolKit's `view` row, the plug-in
    /// window's own namespace. Read live: `View` and `보기` on 2026-09-02; on
    /// 2026-09-29 `affichage` (fr), `visualização` (pt) and `보기` (ko), each the
    /// only AXMenuButton description a watcher recorded in its plug-in window.
    /// In the ten-language run of 2026-09-29 the writer switched the view
    /// through this switcher in de, en, es, it, ja, ko, zh_CN and zh_TW (zh_CN
    /// and zh_TW then answered `param_control_not_found`), but the AXDescription
    /// of those windows was not recorded. Until then the set was derived (2026-09-16)
    /// from the menu-bar `View#mti` row, which backs `viewMenuBar` and whose fr
    /// `Présentation` and pt `Visualizar` this control does not carry, so fr and
    /// pt refused as an unmeasured locale. `View`, `Visualización` and `Vista`
    /// differ from this row's `view`, `visualización` and `vista` only by case,
    /// and `.exact` compares with `caseInsensitiveCompare`. Any other
    /// description must still refuse rather than treating an arbitrary menu
    /// button as the view switcher.
    static let pluginWindowViewSwitcher = LabelSet(
        canonical: "View",
        variants: ["보기", "表示", "Ansicht", "Visualización", "affichage", "Vista", "visualização", "显示", "顯示方式"],
        rationale: "Identifies the plug-in window's Controls/editor AXMenuButton by AXDescription; AXTitle is not a view readback (measured live 2026-09-02 in Compressor, View/보기). The description is the value of MAToolKit's `view` row: read live on 2026-09-29 as affichage (fr), visualização (pt) and 보기 (ko)."
            + " The 2026-09-16 derivation used the menu-bar row `View#mti`, which backs viewMenuBar; its fr Présentation and pt Visualizar are not what this control carries, and fr and pt refused as unmeasured until this row replaced it. View, Visualización and Vista are kept because every match mode is case-insensitive and they equal this row's view, visualización and vista up to case. In the 2026-09-29 ten-language run the writer also switched the view through this switcher in de, es, it, ja, zh_CN and zh_TW; their descriptions were not recorded. MAToolKitHighLevel's `view` row carries the same ten values. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAToolKit.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/view#value"
    )

    /// The measured Controls item in the scoped plugin-window View menu.
    /// `Controls` and `컨트롤` were measured live on 2026-09-02. The other locales are
    /// the values of the MAToolKit row it names (#904), not readings, and the set is
    /// never used as a title readback.
    static let pluginWindowControlsViewMenuItem = LabelSet(
        canonical: "Controls",
        variants: ["컨트롤", "コントロール", "Regler", "Controles", "Commandes", "Controlli", "控制", "控制項目"],
        rationale: "Measured live on 2026-09-02 in Compressor's scoped View menu; use to select Controls only."
            + " Logic 13.0.1 renamed the Traditional Chinese item from 控制 to 控制項目; both stay, since 13.0 has the first."
            + " Extended on 2026-09-28 to every locale Logic ships by reading the row Apple keys this control keyed `PluginWindow_Controls` in MAToolKit.framework's Localizable.strings, the plug-in window's own namespace; the strings this label already carried are each one of that row's own values or a tolerance spelling kept beside them, so nothing measured was dropped and nothing was typed. The plug-in window header this menu belongs to is MAToolKit's (see pluginEditorBypassControl), and MAToolKitHighLevel carries the same ten values; Logic.framework's plain `Controls` row differs in Japanese, German and Traditional Chinese and is not keyed to the plug-in window. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAToolKit.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/PluginWindow_Controls#value"
    )

    /// The measured native-editor item in the scoped plugin-window View menu.
    /// `Editor` and `편집기` are not inferred translations and are never used
    /// as a title readback.
    static let pluginWindowEditorViewMenuItem = LabelSet(
        canonical: "Editor",
        variants: ["편집기", "エディタ", "Éditeur", "编辑器", "編輯程式"],
        rationale: "Restore Editor through the plug-in View menu. Its title differs from the generic accessibility label in Traditional Chinese.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAToolKit.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/PluginWindow_Editor#value"
    )

    /// #405: the "Smart Controls" toggle in a Drummer track's docked Smart Controls
    /// pane. Combined with an AXDialog subrole and an empty window title it forms
    /// the `isSmartControlsWindow` signature that classifies that pane as
    /// NON-blocking (it is tagged AXDialog but, unlike a plugin editor, carries no
    /// close-button attribute, so the plugin-editor signature never matched it).
    /// Until #904 this was English only (OQ-1: the localized label was unverified), so
    /// non-English panes stayed BLOCKING, fail-closed. It now carries the ten values of
    /// Apple's `Smart Controls#acc` row, so a pane in any language Logic ships matches on
    /// Apple's word. No non-English pane has been read live.
    static let pluginWindowSmartControlsControl = LabelSet(
        canonical: "smart controls",
        variants: ["Smart Controls", "Smart Control", "智能控制", "智慧型控制項目"],
        rationale: "Locates the Smart Controls toggle in a Drummer track's docked Smart Controls pane for the non-blocking classifier; read-only classifier. Until 2026-09-28 English only (OQ-1: the localized label was unverified, so non-English panes stayed blocking, fail-closed)."
            + " Extended on 2026-09-28 to every locale Logic ships by reading the row Apple keys this control keyed `Smart Controls#acc` in Apple's own accessibility namespace, the namespace an accessibility name comes from; the strings this label already carried are each one of that row's own values or a tolerance spelling kept beside them, so nothing measured was dropped and nothing was typed. German, Spanish, French and Portuguese ship the English name, so those panes already matched the canonical. Korean ships it with a no-break space between the words, which the exact match does not fold, so Korean, Japanese, Italian and both Chinese now match on Apple's value instead of staying blocking. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Smart%20Controls%23acc#value"
    )

    /// Automation-mode labels that must NOT be read as a plugin display name.
    /// The bare automation-mode label, which must not be read as a plug-in's name.
    ///
    /// Two members before this: a Korean SENTENCE and the English word. The sentence is redundant
    /// -- `pluginAutomationLabelSubstring` catches it in all ten locales, checked value by value
    /// against Apple's `automation enabled` row -- and the word left Korean uncovered, because
    /// Apple's `Read` row is `Read` in nine locales and `읽기` in exactly one. So a Korean slot
    /// labelled with the bare mode was the single case neither rule caught.
    ///
    /// Measured 2026-09-18 on a running Logic 12.3 ko-KR: the 22 automation groups all carry the
    /// full sentence `읽기, 오토메이션이 활성화됨`, so the substring rule is what fires in practice
    /// and this gap has not been hit. The sentence is kept for that reason and the row is added
    /// for the other one.
    static let pluginAutomationLabelExact = LabelSet(
        canonical: "Read",
        variants: ["읽기", "읽기, 오토메이션이 활성화됨"],
        rationale: "Rejects a bare automation-mode slot label (exact) when extracting a plug-in display name; read-only filter. Derived from Apple's own row, which is `Read` in nine locales and `읽기` in Korean; the Korean sentence is the shape live Logic actually renders and is kept beside it. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Read#value"
    )
    static let pluginAutomationLabelSubstring = LabelSet(
        canonical: "automation",
        variants: ["오토메이션", "オートメーション", "automatización", "automazione", "automação", "自动化", "自動混音", "Automation"],
        rationale: "Rejects automation-mode slot labels (substring) when extracting a plugin display name; read-only filter."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/automation#value"
    )

    /// Empty audio-plugin insert-slot button classification.
    /// `audio plug-in`, with the hyphen Logic actually renders. `audio plugin`
    /// stood here and is not a substring of what Logic shows, so this set —
    /// read with `containsAny` — could not match an empty slot on any English
    /// Logic. The Korean form was already right; the Japanese one is new and
    /// measured. Whether anything depended on the label is a separate question:
    /// the call site falls through to `isLanguageNeutralEmptyAudioPluginSlot`,
    /// which is substantial enough that the label may never have been
    /// load-bearing, and that was not measured.
    /// English value: Audio Effect slot
    static let audioPluginSlotLabel = LabelSet(
        canonical: "audio plug-in",
        variants: ["audio effect", "오디오 플러그인", "오디오 이펙트", "オーディオプラグイン", "Audio-Plug-in",
                   "módulo de audio", "plugin audio", "音频插件", "音訊外掛模組", "module audio", "plug-in de áudio",
                   "Audio Effect slot", "Audioeffekt-Slot", "Ranura de efectos de audio", "Slot d’effet audio\u{00A0}",
                   "オーディオエフェクトスロット", "오디오 이펙트 슬롯", "音频效果插槽"],
        rationale: "Classifies an empty audio-plugin insert-slot button; read-only (structural fallback exists). MAMixer's audio plug-in row matches the archived own EN/KO/JA/DE empty-button descriptions; INS_009_InsertSlot Title supplies that button's own Audio Effect help. Legacy fragments remain containment tolerances. This is not plug-in-editor label authority or additional native locale qualification.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/audio%20plug-in#value",
        alsoDerivedFrom: ["logic-canon://quickhelp/QuickHelp/en/INS_009_InsertSlot#Title"]
    )
    static let sendOrIOControlLabel = LabelSet(
        canonical: "send",
        variants: ["센드", "input", "output", "입력", "출력", "Send slot", "센드 슬롯", "センドスロット",
                   "Send-Slot", "Ranura de envío", "Slot d’envoi\u{00A0}", "发送插槽", "Input slot", "입력 슬롯",
                   "入力スロット", "Input-Slot", "Ranura de entrada", "Slot d’entrée\u{00A0}", "输入插槽",
                   "Output slot", "출력 슬롯", "出力スロット", "Output-Slot", "Ranura de salida",
                   "Slot de sortie\u{00A0}", "输出插槽"],
        rationale: "Excludes send/IO buttons from empty audio-plugin slot detection and external-MIDI classification; read-only. Composes the same three own QuickHelp Title authorities used by the routing readers. All six original fragments remain negative containment tolerances, not independent row values or endpoint identity.",
        derivedFrom: "logic-canon://quickhelp/QuickHelp/en/INS_010_SendSlot#Title",
        alsoDerivedFrom: ["logic-canon://quickhelp/QuickHelp/en/INS_012_InputSlot#Title",
                          "logic-canon://quickhelp/QuickHelp/en/INS_014_OutputSlot#Title"]
    )

    /// The strip's EQ thumbnail. It follows its Channel EQ insert's bypass.
    /// Italian, Portuguese and Traditional Chinese Logic publishes no help, so there the caption names the pop-up before it.
    static let sideChainCaption = LabelSet(
        canonical: "Side Chain:",
        variants: ["사이드 체인:", "サイドチェーン:", "Sidechain:", "Cadena lateral:", "Side Chain\u{00A0}:", "Catena laterale:", "侧链：", "側鏈："],
        rationale: "The caption in a plug-in window's header; the Side Chain pop-up stands directly before it among the window's children (13.0.1, en and it, 2027-01-01). Compared whole; Portuguese differs from English only in case.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAToolKit.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/PluginWindow_SideChain#value"
    )

    static let mixerEQButton = LabelSet(
        canonical: "EQ",
        variants: ["Ecualizador", "ÉG", "Equalizador", "均衡器", "等化器"],
        rationale: "Names the channel strip's EQ button; compared whole. French read live 2026-12-25 (Logic 13.0), where a bypass that worked was answered as unconfirmed because only `EQ` was known.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/EQ%23mix#value"
    )

    /// Negative-case table: button labels that are NOT empty insert slots.
    static let nonInsertButtonText = LabelSet(
        canonical: "send",
        variants: [
            "센드", "input", "입력", "output", "출력", "group", "그룹",
            "channel mode", "채널 모드", "eq", "setting", "설정",
            "gain reduction", "게인 축소", "mute", "음소거", "solo", "record", "녹음",
            "monitor", "모니터링", "volume", "볼륨", "fader", "페이더",
            "pan", "패닝", "밸런스",
        ],
        rationale: "Retained measured compound negative fragments excluding non-insert channel-strip buttons from empty-slot enumeration; case-insensitive containment of the own aggregate. These 29 fragments span routing, setting, meters and controls, not one Record menu row. The three qualified own routing-help predicates additionally exclude translated routing slots. No single-row derivation or completeness for every translated control is claimed."
    )

    static let sendButtonPlaceholder = LabelSet(
        canonical: "send button",
        variants: ["보내기 버튼", "センドボタン", "Taste „Send“", "botón Enviar", "bouton envoyer", "pulsante invia", "botão send", "发送按钮", "傳送按鈕"],
        rationale: "An offscreen Send can show this placeholder and a default checkbox value.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/send%20button#value"
    )

    static let externalMIDILane = LabelSet(
        canonical: "External MIDI",
        variants: ["외부 MIDI", "外部MIDI", "Externes MIDI", "MIDI externo", "MIDI externe", "MIDI esterno", "MIDI Externo", "外部 MIDI"],
        rationale: "Whole lane names for the silent import warning. The track type classifier also contains bare MIDI, which is too broad here.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/External%20MIDI#value"
    )

    /// The help of the editor's Flex button is this text and its shortcut, `Show/Hide Flex   F`.
    static let flexToggle = LabelSet(
        canonical: "Show/Hide Flex",
        variants: ["Flex 보기/가리기", "Flexを表示/非表示", "Flex ein-/ausblenden", "Mostrar/ocultar Flex", "Afficher/Masquer Flex",
                   "Mostra/nascondi Flex", "显示/隐藏 Flex", "顯示/隱藏 Flex"],
        rationale: "Identifies the Flex button of the Audio Track Editor by the beginning of its help. Read in all ten languages by the censuses of 2026-12-12; Portuguese differs from Spanish only in case.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Show%2FHide%20Flex#value"
    )

    static let flexPitchMode = LabelSet(
        canonical: "Flex Pitch",
        variants: ["Flex 音高"],
        rationale: "The value of the editor's Flex mode pop-up. Only Traditional Chinese translates it.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Flex%20Pitch#value"
    )

    static let positionBar = LabelSet(
        canonical: "%@ bar",
        variants: ["%@마디", "%@小節", "%@ Takt", "%@ compás", "%@ mesure", "%@ misura", "%@ compasso", "%@ 小节", "%@ 小節"],
        rationale: "The number and unit in a chord position in AXHelp.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAAccessibility.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/%25%40%20bar#value"
    )

    static let positionBars = LabelSet(
        canonical: "%@ bars",
        variants: ["%@마디", "%@小節", "%@ Takte", "%@ compases", "%@ mesures", "%@ misure", "%@ compassos", "%@ 小节", "%@ 小節"],
        rationale: "The number and unit in a chord position in AXHelp.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAAccessibility.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/%25%40%20bars#value"
    )

    static let positionBeat = LabelSet(
        canonical: "%@ beat",
        variants: ["%@개의 비트", "%@拍", "%@ Beat", "%@ tiempo", "%@ temps", "%@ battito", "%@ batida", "%@ 个节拍", "%@ 拍"],
        rationale: "The number and unit in a chord position in AXHelp.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAAccessibility.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/%25%40%20beat#value"
    )

    static let positionBeats = LabelSet(
        canonical: "%@ beats",
        variants: ["%@개의 비트", "%@拍", "%@ Beats", "%@ tiempos", "%@ temps", "%@ battiti", "%@ batidas", "%@ 个节拍", "%@ 拍"],
        rationale: "The number and unit in a chord position in AXHelp.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAAccessibility.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/%25%40%20beats#value"
    )

    static let positionDivision = LabelSet(
        canonical: "%@ division",
        variants: ["%@개의 디비전", "%@ディビジョン", "%@ Rasterwert", "%@ división", "%@ divisione", "%@ divisão", "%@ 个等份", "%@ 細分"],
        rationale: "The number and unit in a chord position in AXHelp.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAAccessibility.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/%25%40%20division#value"
    )

    static let positionDivisions = LabelSet(
        canonical: "%@ divisions",
        variants: ["%@개의 디비전", "%@ディビジョン", "%@ Rasterwerte", "%@ divisiones", "%@ divisioni", "%@ divisões", "%@ 个等份", "%@ 細分"],
        rationale: "The number and unit in a chord position in AXHelp.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAAccessibility.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/%25%40%20divisions#value"
    )

    static let positionTick = LabelSet(
        canonical: "%@ tick",
        variants: ["%@번의 틱", "%@ティック", "%@ Tick", "%@ tic", "%@ 个 Tick", "%@ 個 Tick"],
        rationale: "The number and unit in a chord position in AXHelp.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAAccessibility.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/%25%40%20tick#value"
    )

    static let positionTicks = LabelSet(
        canonical: "%@ ticks",
        variants: ["%@번의 틱", "%@ティック", "%@ Ticks", "%@ tics", "%@ tick", "%@ 个 Tick", "%@ 個 Tick"],
        rationale: "The number and unit in a chord position in AXHelp.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAAccessibility.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/%25%40%20ticks#value"
    )

    /// Logic inserts a number into a translated unit or appends it to a device name.
    /// Only the placeholder is variable. A unit may touch its number or use a nonbreaking space.
    struct NumberedLabel {
        private let expression: NSRegularExpression?

        init(_ templates: [String]) {
            let alternatives = templates.compactMap { template -> String? in
                let parts = template.components(separatedBy: "%@")
                guard parts.count == 2 else { return nil }
                func literal(_ part: String) -> String {
                    part.split(whereSeparator: \.isWhitespace)
                        .map { NSRegularExpression.escapedPattern(for: String($0)) }
                        .joined(separator: #"\s+"#)
                }
                let gap = parts[0].last?.isWhitespace == true ? #"\s+"# : ""
                return literal(parts[0]) + gap + #"\d+\s*"# + literal(parts[1])
            }
            expression = try? NSRegularExpression(
                pattern: "(?:" + alternatives.joined(separator: "|") + ")(?![a-z])",
                options: .caseInsensitive)
        }

        func matches(_ text: String, at start: String.Index, whole: Bool = false) -> Bool {
            guard let match = expression?.firstMatch(in: text, options: .anchored,
                range: NSRange(start..., in: text)) else { return false }
            return !whole || Range(match.range, in: text)?.upperBound == text.endIndex
        }
    }

    static let numberedGMDevice = NumberedLabel(trackTypeGMDevice.labels.map { $0 + " %@" })
    static let chordBar = NumberedLabel(positionBar.labels + positionBars.labels)
    // The short forms are also observed in Korean AXHelp (3 비트, 2 디비전, 121 틱).
    static let chordBeat = NumberedLabel(positionBeat.labels + positionBeats.labels
        + (beatSliderLabel.labels + beatsUnitWord.labels).map { "%@ " + $0 })
    static let chordDivision = NumberedLabel(positionDivision.labels + positionDivisions.labels
        + subdivisionSliderLabel.labels.map { "%@ " + $0 })
    static let chordTick = NumberedLabel(positionTick.labels + positionTicks.labels
        + tickSliderLabel.labels.map { "%@ " + $0 })

    static func isExternalMIDILane(_ name: String) -> Bool {
        // Keep the two legacy English aliases. Neither is an External MIDI lane localization.
        trackTypeGMDevice.containsAny(in: name) || externalMIDILane.containsAny(in: name)
            || name.lowercased().contains("general midi") || name.lowercased().contains("external instrument")
    }

    /// Track-type classification tokens (read-only; `inferTrackType`). Centralized
    /// per round-1 #6 — the 오디오/악기 tokens were previously inline. Scanned with
    /// `.containsAny` over the already-lowercased header aggregate, which is
    /// diacritic-sensitive and case-insensitive — behavior-identical to the inline
    /// lowercased `String.contains` they replaced. The CALLER preserves the exact
    /// precedence order (GM Device wins over audio per #131). None gate a
    /// State-A success.
    static let trackTypeGMDevice = LabelSet(
        canonical: "gm device",
        variants: ["GM 기기", "GMデバイス", "GM-Gerät", "Dispositivo GM", "Appareil GM", "通用 MIDI 设备", "GM 裝置"],
        rationale: "Classifies a GM Device external-MIDI strip; MUST win over .audio (#131 silent-bounce guard); read-only."
            + " Extended on 2026-09-28 to every locale Logic ships by reading the row Apple keys this control keyed `GM Device` in Logic.framework's Localizable.strings; the strings this label already carried are each one of that row's own values or a tolerance spelling kept beside them, so nothing measured was dropped and nothing was typed. `GMDevice.strings 5.title` also reads GM Device in English; it titles the GM device editor's window and differs in French, so it is not this header's word. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/GM%20Device#value"
    )
    static let trackTypeAudio = LabelSet(
        canonical: "audio",
        variants: ["오디오", "オーディオ", "Áudio", "音频", "音訊"],
        rationale: "Classifies an audio track by header aggregate; read-only classifier."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://nibstrings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FAdvancedSearch.strings/en/34.title#value"
    )
    static let trackTypeInstrument = LabelSet(
        canonical: "instrument",
        variants: ["software", "악기", "音源", "instrumento", "strumento", "乐器", "樂器"],
        rationale: "Classifies a software-instrument track; read-only classifier."
            + " Extended on 2026-09-26 to every locale Logic ships by reading the row Apple keys this control keyed `instrument` in MAAudioUnitSupport.framework's Localizable.strings, the unit Scripts/derive_label_variants.py resolves it to; the strings this label already carried are each one of that row's own values or a tolerance spelling kept beside them, so nothing measured was dropped and nothing was typed. `software` stays as the tolerance it was. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAAudioUnitSupport.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/instrument#value"
    )
    static let trackTypeDrummer = LabelSet(
        canonical: "drummer",
        variants: ["鼓手"],
        rationale: "Matches the Drummer radio button and the player in a region name exactly, ignoring case. Header classification also uses this noun by containment.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Drummer#value"
    )
    static let trackTypeExternalMIDI = LabelSet(
        canonical: "external",
        variants: ["midi", "External MIDI", "외부 MIDI", "外部MIDI", "Externes MIDI", "MIDI externo", "MIDI externe", "MIDI esterno", "外部 MIDI"],
        rationale: "Classifies an external-MIDI track; read-only classifier."
            + " Extended on 2026-09-28 to every locale Logic ships by reading the row Apple keys this control keyed `External MIDI` in Logic.framework's Localizable.strings; the strings this label already carried are each one of that row's own values or a tolerance spelling kept beside them, so nothing measured was dropped and nothing was typed. Every value carries MIDI, which this set already matched by containment, so the classifier's answer does not move. Portuguese differs from Spanish only in case and is carried once. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/External%20MIDI#value"
    )
    static let trackTypeAux = LabelSet(
        canonical: "aux",
        variants: ["Aux.", "辅助"],
        rationale: "Classifies an aux track by the shipped Logic Aux noun, also used by mixerTypeFilterAux. The existing lowercase containment tolerance remains; this is not track/strip association or native locale qualification.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Aux#value"
    )
    static let trackTypeBus = LabelSet(
        canonical: "bus",
        variants: ["버스", "バス", "总线", "匯流排"],
        rationale: "Classifies a bus track; read-only classifier."
            + " Logic 13 removed MAToolKit's lowercase bus row; Logic.framework's Bus row carries exactly these ten locale values. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Bus#value"
    )
    static let trackTypeMaster = LabelSet(
        canonical: "master",
        variants: ["stereo out"],
        rationale: "Retained Master/Stereo Out header-aggregate fragments; read-only classifier. The matching Bass Amp Master candidate names a plug-in parameter, not this header/default-output name. A plain Master row alone also cannot establish the Stereo Out name provider or distinguish a user-assigned name. No new track/strip association or translated default name is inferred."
    )

    /// Track-header pan slider locator (header-level).
    /// No longer consulted in production as of 2026-08-24. `headerPanSliderCandidates` was its only
    /// caller and now uses `sliderPanHint` via `sliderText`, which reads `AXHelp` and is what
    /// identifies the same control on a mixer strip — this set searched children's `AXDescription`
    /// and measured zero survivors on every header.
    ///
    /// Left in place rather than deleted. Its `팬` variant is not in `sliderPanHint`, so removing it
    /// would drop a label from the repository on the strength of one measurement, in one locale, on
    /// one Logic version — a narrowing dressed up as a cleanup. Whether `팬` belongs in
    /// `sliderPanHint`, and whether this set should then go, is a separate question with its own
    /// evidence: no tree measured so far contains `팬` at all, and `팬` does not occur inside
    /// `패닝` (different syllables), so it has never been the variant doing the work.
    static let headerPanHint = LabelSet(
        canonical: "pan",
        variants: ["팬", "밸런스", "パン", "Panning", "声像", "相位", "聲像"],
        rationale: "Retired locator for the track-header pan slider; superseded by sliderPanHint. Japanese added 2026-09-07 by aligning the en-US and ja-JP navigation-free censuses of 2026-09-05 (#795): 1005 of 1031 rows align as matching blocks, and this label's element was read at the inspector strip's pan slider."
            + " Extended on 2026-09-26 to every locale Logic ships by reading the row Apple keys this control keyed `Pan#par` in Apple's own namespace; the strings this label already carried are each one of that row's own values or a tolerance spelling kept beside them, so nothing measured was dropped and nothing was typed. `팬` and `밸런스` stay as the readings they were. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Pan%23par#value"
    )

    static let trackHiddenViewControl = LabelSet(
        canonical: "Show/Hide Hidden Tracks",
        variants: ["가려진 트랙 보기/가리기", "非表示にしたトラックを表示/非表示",
                   "Ausgeblendete Spuren ein-/ausblenden", "Mostrar/ocultar pistas ocultas",
                   "Afficher/Masquer les pistes masquées", "Mostra/nascondi tracce nascoste",
                   "Mostra/oculta as pistas ocultas", "显示/隐藏隐藏的轨道", "顯示/隱藏已隱藏的音軌"],
        rationale: "Identifies the hidden-track view checkbox inside the held Tracks legend, without AXHelp. Values are derived from Apple's localized row; runtime hidden-state evidence remains separate from saved track counts or whole population completeness.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Show%2FHide%20Hidden%20Tracks#value"
    )

    /// Track-header rail description (normalized exact match).
    /// No `derivedFrom`: this is a composition, not one row's values. The template and the noun,
    /// multiplied in check-new-labelsets-name-a-row.py against LABELSETS-WITHOUT-A-ROW.json:
    /// logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/%25%40%20header#value
    /// English value: %@ header
    /// logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Tracks#value
    /// English value: Tracks
    static let trackHeadersDescription = LabelSet(
        canonical: "track headers",
        variants: ["track header", "tracks header", "tracks headers", "트랙 헤더", "Spuren Titel",
                   "トラックヘッダ", "Cabecera de Pistas", "En-tête Pistes", "Intestazione di Tracce", "Cabeçalho de Pistas", "轨道 标头", "音軌 標題"],
        rationale: "Identifies the track-header rail by normalized description; read-only classifier (structural detection preferred). German read 2026-09-12 off the de-DE navigation-free census of that day (#876), where it is the AXDescription of the AXGroup this label addresses; the spelling carries its capitals because Logic renders them."
            + " Japanese added 2026-09-18. It was ALREADY MEASURED -- `Scripts/livekit/evidence.py`"
            + " has carried `トラックヘッダ` in its `Tracks header` aliases -- and"
            + " `check-livekit-locale-aliases.py` had been reporting the policy's lack of it as a"
            + " warning that exits 0. A measured spelling the product cannot match is a language"
            + " the product does not work in, so that guard now fails instead, and this was the"
            + " one entry standing between it and doing so."
            + " Extended on 2026-09-28 (#904) to every locale Logic ships by composition: the track-header rail's description is Apple's `%@ header` template in Logic.framework's Localizable.strings with the `Tracks` noun as its argument. The Korean, Japanese, German members this set already carried are exactly that composition, so the other languages are its values rather than new readings. No row holds the whole string, so there is no `derivedFrom`; docs/canon/LABELSETS-WITHOUT-A-ROW.json records the composition."
    )

    /// The Event tab of the List Editors pane, by `AXDescription`.
    ///
    /// `EventListReadbackCollector` compared this description against the literal `"Event"`, so on
    /// a Logic running in any other language the tab could not be found and the collector threw
    /// `eventTabNotFound` — a readback that cannot start rather than one that reads wrong.
    /// Measured 2026-08-29 on a Korean Logic: the four list tabs describe themselves
    /// `이벤트`, `마커`, `템포`, `조표 및 박자표`.
    static let eventListTab = LabelSet(
        canonical: "event",
        variants: ["이벤트", "イベント", "Evento", "Évènement", "事件"],
        rationale: "Identifies the Event tab of the List Editors pane; the collector presses it."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control, keyed `StrTabBtnLabel` in Apple's own namespace; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/StrTabBtnLabel%7C%7C%7CEvent#value"
    )

    /// Choose-Project picker window title markers.
    static let projectPickerWindow = LabelSet(
        canonical: "프로젝트 선택",
        variants: ["choose a project", "choose project", "new from template",
                   "プロジェクトを選択", "Wähle ein Projekt aus", "Seleccionar un proyecto", "Choisir un projet",
                   "Scegli un progetto", "Escolha um projeto", "选取项目", "選擇計畫案"],
        rationale: "Identifies chooser-shaped AXWindow titles; a title alone is not document identity. Document counting and track readers also inspect the raw AXDocument status and payload."
            + " The eight added titles are the own Choose a Project row's values in Logic.framework Localizable.strings, already carried by projectChooserWindowTitle. Installed Logic 12.3 (6674) arm64 CLgAppManager._openNewProjectDialogSelectingCategoryID: obtains the Logic bundle through bundleForClass(MAContentPackageManager), localizes this key and passes the result to MANewProjectDialog.window.setTitle:. The bundle getter has an explicit mainBundle fallback when bundleForClass returns nil. This is static ownership evidence, not fresh AX or ten-locale native qualification; existing canonical and legacy contains markers are retained.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Choose%20a%20Project#value"
    )

    /// Region container "Track Content" group (normalized exact match).
    ///
    /// `トラックコンテンツ` is measured, not translated: on a ja-JP Logic 12.3
    /// (build 6674) the arrange canvas is an AXGroup whose AXDescription is
    /// exactly that string, at
    /// `…/AXSplitGroup/AXScrollArea/AXGroup[トラックコンテンツ]`. Without it
    /// `logic_project get_regions` failed with `channels_exhausted` on a
    /// Japanese UI while the identical call succeeded in English — #778.
    ///
    /// No `derivedFrom`: this is a composition, not one row's values. The template and the noun,
    /// multiplied in check-new-labelsets-name-a-row.py against LABELSETS-WITHOUT-A-ROW.json:
    /// logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/%25%40%20contents#value
    /// English value: %@ contents
    /// logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Tracks#value
    /// English value: Tracks
    static let trackContentExplicit = LabelSet(
        canonical: "트랙 콘텐츠",
        variants: ["track content", "track contents", "tracks content", "tracks contents",
                   "トラックコンテンツ", "Spuren enthält", "Contenido de Pistas", "Pistes contenus", "Contenuto di Tracce", "Conteúdos de Pistas", "“轨道”内容", "音軌 內容"],
        rationale: "Identifies the arrange Track-Content group by normalized description; read-only classifier. German read 2026-09-12 off the de-DE navigation-free census of that day (#876), where it is the AXDescription of the AXGroup this label addresses; the spelling carries its capitals because Logic renders them."
            + " Extended on 2026-09-28 (#904) to every locale Logic ships by composition: the Track-Content group's description is Apple's `%@ contents` template in Logic.framework's Localizable.strings with the `Tracks` noun as its argument. The Korean, Japanese, German members this set already carried are exactly that composition, so the other languages are its values rather than new readings. No row holds the whole string, so there is no `derivedFrom`; docs/canon/LABELSETS-WITHOUT-A-ROW.json records the composition."
    )
    /// Fallback for a canvas that is labelled `Contents` rather than
    /// `Tracks contents`. It has NO Japanese form on purpose: the ja-JP census
    /// of this surface shows no AXGroup whose description is `コンテンツ`, and
    /// of the eight rows whose text contains that substring, three are menu
    /// titles, four are help sentences on unrelated controls, and the eighth is
    /// the explicit `トラックコンテンツ` group above. A variant written here
    /// from the explicit form would be a translation of a string Logic does not
    /// show on its own.
    static let trackContentGeneric = LabelSet(
        canonical: "콘텐츠",
        variants: ["content", "contents"],
        rationale: "Retained generic content-group fallback by normalized whole description, distinct from the derived explicit Tracks contents composition. The archived Japanese surface has no generic コンテンツ group; menu/help occurrences do not establish one. No generic Japanese member is invented, and the measured English/Korean fallback remains."
    )

    /// Region-kind classification by name+help substring.
    /// English value: Session Player
    static let regionKindDrummer = LabelSet(
        canonical: "drummer",
        variants: ["session player", "드러머", "세션 플레이어", "Session Player", "鼓手", "伴奏乐手"],
        rationale: "Classifies a drummer / session-player region from its own name/help; read-only. The two Logic noun rows supply shipped locale values; existing Korean and English containment fragments remain. This does not infer region ancestry, a track/strip association, or native locale qualification.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Drummer#value",
        alsoDerivedFrom: ["logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Session%20Player#value"]
    )
    static let regionKindMidi = LabelSet(
        canonical: "midi",
        variants: [],
        rationale: "Classifies a region as MIDI content; read-only."
            + " Extended on 2026-09-28 to every locale Logic ships by reading the row Apple keys this control keyed `MIDI` in Logic.framework's Localizable.strings; the strings this label already carried are each one of that row's own values or a tolerance spelling kept beside them, so nothing measured was dropped and nothing was typed. The value is MIDI in every locale, so no member was added; the row is what now says so. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/MIDI#value"
    )
    static let regionKindAudio = LabelSet(
        canonical: "audio",
        variants: ["오디오", "オーディオ", "Áudio", "音频", "音訊"],
        rationale: "Classifies a region as audio content; read-only."
            + " Extended on 2026-09-16 to every locale Logic ships by reading the row Apple keys this control; the strings this label already carried are each one of that row's own values, so nothing measured was dropped and nothing was typed. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://nibstrings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FAdvancedSearch.strings/en/34.title#value"
    )

    /// Region detection by AXHelp keyword.
    /// Identifies a channel strip's OUTPUT slot by its AXHelp string (#291).
    ///
    /// Measured on Logic Pro 12.3, English: the slot is an `AXButton` whose help reads "Output slot.
    /// Click and hold to choose the channel strip output…" and whose DESCRIPTION carries the current
    /// destination ("Stereo Output"). The send slot beside it is described only as "send button" and,
    /// when empty, exposes no `AXValue`, `AXValueDescription` or `AXTitle` at all — so an output can
    /// be read and a send destination cannot.
    ///
    /// The variants list grows when a locale is actually observed, not when one is translated.
    /// ko-KR observed 2026-09-04 on Logic 12.3 (6674): four output slots on the open project, each
    /// `AXButton` help `출력 슬롯. 채널 스트립 신호가 전송되는 채널 스트립 출력 대상을 선택하려면 길게
    /// 클릭합니다.` and each described `Stereo Output` — so the description stays English here while
    /// the help does not, and the help is what identifies the slot.
    ///
    /// Until that reading existed the list was empty and this reader returned nil on every strip of
    /// a Korean Logic. `live_291_output_slot_is_read` is what surfaced it: the product published no
    /// output while a second instrument read four off the same screen.
    ///
    /// Widened on 2026-09-27 (#291) to every locale Logic ships by DERIVATION: the help's first
    /// sentence is the Title of QuickHelp row `INS_014_OutputSlot`, and Apple pins that row in all
    /// ten languages. Italian, Portuguese and Traditional Chinese keep the English title, so six
    /// members cover ten. Apple's French value carries a trailing space; the match is a substring,
    /// so it is stored without one. The Korean member stays the 2026-09-04 live reading, which is
    /// also the row's value. On 2026-09-27 it matched 19 output slots in each of the ten languages
    /// (`docs/observations/2026-09-27-<locale>-endpoints-and-send-slots.json`).
    static let outputSlotHelpKeyword = LabelSet(
        canonical: "output slot",
        variants: ["출력 슬롯", "出力スロット", "Output-Slot", "Ranura de salida", "Slot de sortie",
                   "输出插槽"],
        rationale: "Detects a channel strip's output slot by its AXHelp string; read-only classifier."
            + " Widened on 2026-09-27 to every locale Logic ships by reading the QuickHelp row whose"
            + " Title is the help's first sentence; it, pt and zh_TW keep the English title, so six"
            + " members cover ten languages. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://quickhelp/QuickHelp/en/INS_014_OutputSlot#Title"
    )

    /// Identifies a channel strip's INPUT slot by its AXHelp string (#291).
    ///
    /// Measured on Logic Pro 12.3, English, on an audio track: the slot is an `AXButton` whose help
    /// reads "Input slot. Choose the channel strip input source…" and whose DESCRIPTION carries the
    /// current source ("Input 1"). A software-instrument strip has no such button at all, so an
    /// absent input there is the truth rather than a gap.
    ///
    /// The keyword is the full phrase "input slot" and not "input", because the same strip carries an
    /// `AXButton` whose help begins "Input Monitoring button. Hear incoming signal…" — a prefix match
    /// on the word alone would publish the monitoring toggle as an input source.
    ///
    /// ko-KR observed 2026-09-04 on Logic 12.3 (6674): one input slot on the open project, help
    /// `입력 슬롯. 채널 스트립 입력 소스를 선택합니다. 오디오 기기…`, described `입력 1`.
    ///
    /// The neighbour hazard survives translation and is one word wide on both sides: the monitoring
    /// button's help reads `입력 모니터링 버튼. 녹음 활성화가 되지 않은…`, which shares its first word
    /// with `입력 슬롯` exactly as `Input Monitoring` shares one with `Input slot`. Matching the full
    /// phrase rather than the word is what keeps the toggle from being published as a source.
    ///
    /// Widened on 2026-09-27 (#291) from QuickHelp row `INS_012_InputSlot`, the same way and with
    /// the same three English-keeping locales as the output slot. The neighbour hazard above holds
    /// in every language the row was read for as far as the title goes: `Output-Slot` does not
    /// contain `Input-Slot`, `Ranura de salida` does not contain `Ranura de entrada`; whether each
    /// locale's Input Monitoring help shares more than its first word is unmeasured outside en/ko.
    static let inputSlotHelpKeyword = LabelSet(
        canonical: "input slot",
        variants: ["입력 슬롯", "入力スロット", "Input-Slot", "Ranura de entrada", "Slot d’entrée",
                   "输入插槽"],
        rationale: "Detects a channel strip's input slot by its AXHelp string; read-only classifier."
            + " Widened on 2026-09-27 to every locale Logic ships by reading the QuickHelp row whose"
            + " Title is the help's first sentence; it, pt and zh_TW keep the English title."
            + " Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://quickhelp/QuickHelp/en/INS_012_InputSlot#Title"
    )

    /// Identifies a channel strip's SEND slot by its AXHelp string (#291).
    ///
    /// Measured 2026-09-27 on Logic 12.3 (6674), ko and en
    /// (`docs/observations/2026-09-27-an-assigned-send-is-a-group-named-by-its-destination-beside-its-knob.json`):
    /// the EMPTY send slot is an `AXButton` whose help begins `Send slot.` and which is described
    /// only as `send button`. An ASSIGNED send is not such a button: it is an `AXGroup` with no
    /// help, so this set finds empty slots only, and what finds an assigned one is the knob the
    /// next set identifies. The 2026-09-13 reading took the button before that knob for the
    /// assigned slot; it was the empty slot Logic adds below it.
    ///
    /// Ten locales by derivation from QuickHelp row `INS_010_SendSlot`; it, pt and zh_TW keep the
    /// English title. On 2026-09-27 it found 19 empty send slots in each of the ten languages
    /// (`docs/observations/2026-09-27-<locale>-endpoints-and-send-slots.json`).
    static let sendSlotHelpKeyword = LabelSet(
        canonical: "Send slot",
        variants: ["센드 슬롯", "センドスロット", "Send-Slot", "Ranura de envío", "Slot d’envoi",
                   "发送插槽"],
        rationale: "Detects a channel strip's send slot by its AXHelp string; read-only classifier."
            + " Ten locales derived on 2026-09-27 from the QuickHelp row whose Title is the help's"
            + " first sentence. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://quickhelp/QuickHelp/en/INS_010_SendSlot#Title"
    )

    /// Identifies the level knob Logic grows beside an ASSIGNED send (#291).
    ///
    /// Measured 2026-09-13 and 2026-09-27 on Logic 12.3 (6674): before a send is assigned the strip
    /// has no such element; after one is, an `AXSlider` described `send knob` (`센드 노브` in
    /// Korean) whose help begins `Send Level knob.` is the next sibling of the `AXGroup` that is the
    /// assigned slot. Its presence is the evidence of occupancy the reader uses; its VALUE decides
    /// nothing, because a send at minus infinity or under automation is still a send.
    ///
    /// Ten locales by derivation from QuickHelp row `INS_011_SendLevelKnob`; it, pt and zh_TW keep
    /// the English title. The Spanish and Simplified Chinese titles carry Apple's typographic
    /// quotes, which are part of the string and stored as such.
    static let sendLevelKnobHelpKeyword = LabelSet(
        canonical: "Send Level knob",
        variants: ["센드 레벨 노브", "センドレベルノブ", "Send-Drehregler", "Botón “Nivel de envío”",
                   "Potentiomètre Niveau d’envoi", "“发送电平”旋钮"],
        rationale: "Detects the send level knob that appears beside an assigned send; read-only"
            + " classifier of send-slot occupancy. Ten locales derived on 2026-09-27 from the"
            + " QuickHelp row whose Title is the help's first sentence. Checked offline by"
            + " Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://quickhelp/QuickHelp/en/INS_011_SendLevelKnob#Title"
    )

    /// The output slot's description when the strip goes to the main output (#291).
    ///
    /// Two of Apple's rows. Logic 13.0 describes the slot with `Stereo Out`: all ten locales read
    /// on 2026-12-12 (the `mixer-channel_strips` censuses), ko-KR again on 2026-12-23. Logic 12 used
    /// `Stereo Output`, whose value stays English in ko and ja. Matched whole (`.exact`), never as a
    /// prefix: `Output` alone is the PHYSICAL prefix below, and neither may classify as one.
    static let stereoOutputLabel = LabelSet(
        canonical: "Stereo Out",
        variants: ["스테레오 출력", "ステレオ出力", "Stereo-Ausgang", "Salida estéreo", "Sortie stéréo",
                   "Uscita stereo", "Saída Estéreo", "立体声输出", "立體聲輸出", "Stereo Output", "Stereo-Ausgabe"],
        rationale: "Classifies an output slot description as the main stereo output; read-only"
            + " classifier consumed by the routing graph. Both rows are Apple's, checked offline by"
            + " Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Stereo%20Out#value",
        alsoDerivedFrom: ["logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Stereo%20Output#value"]
    )

    /// The Dim button, which only the Mixer's Master strip has.
    static let masterStripDimButton = LabelSet(
        canonical: "dim",
        variants: ["ディム", "dimmen", "atenuar", "diminuição", "衰减", "變暗"],
        rationale: "Tells the Master strip from a track named Master; read-only.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/dim#value"
    )

    /// The output slot's description when the strip is routed nowhere (#291).
    ///
    /// Measured en 2026-09-11 on the output experiment: `No Output` is a real destination Logic
    /// draws, and a strip left there has no output menu to recover through — which is why this is
    /// an OBSERVED state and not the absence of one. Four of Apple's tables carry this string and
    /// all four agree in every one of the ten languages; MAMixer's row is cited because the slot is
    /// the Mixer's, and no member would change under any of the other three.
    static let noOutputLabel = LabelSet(
        canonical: "no output",
        variants: ["출력 없음", "出力なし", "Kein Ausgang", "Sin salida", "Pas de sortie", "Nessuna uscita",
                   "Sem Saída", "没有输出", "沒有輸出"],
        rationale: "Classifies an output slot description as routed to no output; read-only"
            + " classifier consumed by the routing graph. Ten locales derived on 2026-09-27 from"
            + " Apple's row; the four tables carrying this string agree in every locale. Checked"
            + " offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/No%20Output#value"
    )

    /// Generic caption on an already Help-identified, unassigned input control.
    /// This label never identifies a control or establishes its assignment.
    static let unassignedInputSlotLabel = LabelSet(
        canonical: "Input",
        variants: ["입력", "入力", "Eingang", "Entrada", "Entrée", "Ingresso", "输入", "輸入"],
        rationale: "Restricts native read-only popup acquisition on the held input control;"
            + " all ten locale values are derived from Apple's MAMixer Input row.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Input#value"
    )

    /// A positively checked neutral input-menu item, not a Bus assignment.
    static let noInputMenuLabel = LabelSet(
        canonical: "No Input",
        variants: ["입력 없음", "Kein Eingang", "Sin entrada", "Pas d’entrée", "Nessun input",
                   "Sem Entrada", "没有输入", "沒有輸入項目"],
        rationale: "Scopes cleanup of the request's own native No Input popup, without"
            + " widening the bus-only getter; all ten locales derive from Apple's MAMixer row.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/No%20Input#value"
    )

    /// The word an output slot's description BEGINS with when the strip goes to a bus (#291).
    ///
    /// Logic composes the label from the template `Bus %d` in the same table as the cited row, and
    /// that template's prefix is this row's value in every one of the ten languages — which is what
    /// makes a plain-word row the right citation for a prefix. Two things the template also says
    /// and this set cannot: Japanese composes `バス%d` with NO space before the number, and
    /// Traditional Chinese `匯流排 %d` with one, so a consumer parsing the number after this prefix
    /// must accept either. Matched as a prefix (`.prefix`); the number is the consumer's to parse.
    ///
    /// MAMixer's own `Bus` row keeps English for ko where this one says `버스`; the canonical
    /// covers a ko `Bus 3` case-insensitively and the row's value is carried beside it, so a Korean
    /// Logic drawing either is recognised. Read on 2026-09-27: a Korean strip sent to a bus was
    /// described with this row's Korean value, and a Japanese one with a space before the number,
    /// unlike the Japanese template
    /// (`docs/observations/evidence/2026-09-27-<locale>-endpoints-and-send-slots.json`).
    static let busOutputLabelPrefix = LabelSet(
        canonical: "bus",
        variants: ["버스", "バス", "总线", "匯流排"],
        rationale: "Classifies an output slot description as a bus by its leading word; read-only"
            + " prefix classifier consumed by the routing graph. Ten locales derived on 2026-09-27"
            + " from Apple's row, whose values are the prefixes of the `Bus %d` template in the same"
            + " table. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Bus#value"
    )

    /// The word an output slot's description BEGINS with when the strip goes to a physical output
    /// pair or channel (#291): `Output 3-4`, measured en 2026-09-11.
    ///
    /// The original Logic.framework `Output#mix` row and all existing JA/IT spellings remain
    /// supported. That row reads English `Output` in German, whereas the Mixer's own `Output`
    /// row reads `Ausgang`. The existing output-assignment reader already parses `Ausgang 3-4`
    /// through that own row; the graph must recognize it too. These are runtime numeric labels,
    /// not whole template values derived from an `Output %d-%d` row.
    ///
    /// A PREFIX, and the reason `Stereo Output` is matched whole by its own set: `output` is inside
    /// it, and a containment match here would file the main output as a physical one.
    static let physicalOutputLabelPrefix = LabelSet(
        canonical: "output",
        variants: ["출력", "出力", "Salida", "Sortie", "Uscita", "Saída", "输出", "輸出", "Ausgang"],
        rationale: "Classifies an output slot description as a physical output by its leading word;"
            + " read-only prefix classifier consumed by the routing graph. Ten locales derived on"
            + " 2026-09-27 from Apple's `Output#mix` row; all existing members are preserved."
            + " The installed Logic 12.3 (6674) Mixer's own Output row adds German Ausgang, also"
            + " consumed by OutputAssignment's existing pair parser. The historical ko/de pair"
            + " readings and the retained R1 limitation are recorded by e42c5453; this repair's"
            + " cached-resource witnesses are not a fresh native read or a binary factory proof."
            + " Numeric and anchored-prefix checks remain with the existing consumer."
            + " Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Output%23mix#value",
        alsoDerivedFrom: [
            "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Output#value",
        ]
    )

    /// en measured 2026-09-09 on Logic 12.3 (6674), inspector channel strip: an `AXButton` whose
    /// help reads `MIDI Effect slot. Insert a MIDI effect. Click an occupied slot to open the
    /// plug-in.`, described `MIDI plug-in`.
    ///
    /// The full phrase again, and here the neighbour is two words wide rather than one: every
    /// strip that has this one ALSO has `Audio Effect slot`, so a match on `effect slot` would
    /// report an audio track's insert as a MIDI effect slot and make every strip an instrument.
    ///
    /// What this set does NOT establish, and the reason it is not enough on its own: a DRUMMER
    /// track's strip carries the identical slot. Measured the same day on `SoCal`
    /// (`create_drummer`) and `Studio Grand` (`create_instrument`) — same slot, different
    /// instrument-group description, and that description is the plug-in loaded rather than the
    /// kind of track. So this set marks the instrument FAMILY and narrowing it further is a
    /// confident wrong answer on every drummer track.
    static let midiEffectSlotHelpKeyword = LabelSet(
        canonical: "midi effect slot",
        variants: ["MIDI 이펙트 슬롯", "MIDIエフェクトスロット", "MIDI-Effekt-Slot", "Ranura de efectos MIDI", "Slot d’effet MIDI", "MIDI 效果插槽"],
        rationale: "Detects a channel strip's MIDI effect slot by its AXHelp string; read-only classifier."
            + " Widened on 2026-09-28 to every locale Logic ships by reading the QuickHelp row whose Title is the help's first sentence, as inputSlotHelpKeyword does; it, pt and zh_TW keep the English title, and the French title's trailing no-break space is not carried, as the input slot's was not. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://quickhelp/QuickHelp/en/INS_086_MidiSlot#Title"
    )

    /// The inspector's channel strip for the SELECTED track: an `AXLayoutItem` whose help BEGINS
    /// with this phrase. Verbatim from the 2026-09-05 navigation-free censuses:
    ///
    ///     en-US  `Left inspector channel strip. Control the signal of the selected track…`
    ///     ko-KR  `왼쪽 인스펙터 채널 스트립. 믹서를 열지 않고 선택한 트랙의 신호를 제어합니다.`
    ///     ja-JP  `インスペクタの左チャンネルストリップ. 選択したトラックの信号をコントロールします。`
    ///
    /// A PREFIX and not a substring, and the ko-KR census is why that distinction is load-bearing
    /// rather than tidy. The RIGHT strip's help reads
    /// `오른쪽 인스펙터 채널 스트립. … 왼쪽 인스펙터 채널 스트립의 출력 채널 스트립을 표시합니다.` —
    /// it CONTAINS the left strip's phrase in a later sentence, so a substring match selects the
    /// wrong element. Found by review 2026-09-09, after the first version of this set matched by
    /// substring while calling itself a prefix.
    ///
    /// Note the Japanese word order: the modifier follows the noun, so the phrase is not a
    /// translation of the English one and could not have been derived from it.
    static let inspectorChannelStripHelpPrefix = LabelSet(
        canonical: "left inspector channel strip",
        variants: ["왼쪽 인스펙터 채널 스트립", "インスペクタの左チャンネルストリップ", "Linkes Informationsfenster für Channel-Strip", "Canal de inspector izquierdo", "Tranche de console d’inspecteur gauche", "左检查器通道条"],
        rationale: "Identifies the inspector's channel strip for the selected track; read-only locator. Matched as a PREFIX: the right inspector strip's help contains the left strip's phrase in a later sentence (ko-KR census 2026-09-05), so a substring match selects the wrong element."
            + " Widened on 2026-09-28 to every locale Logic ships by reading the QuickHelp row whose Title is the help's first sentence; the Korean and Japanese members read live are that row's values, and it, pt and zh_TW keep the English title, and the French title's trailing no-break space is not carried, as the input slot's was not. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://quickhelp/QuickHelp/en/INS_005_LeftArrangeCS#Title"
    )

    /// en measured 2026-09-09 on an `create_external_midi` track (`Off 1`): its strip has NO
    /// output slot, NO send slot, NO audio effect slot and no EQ, and instead carries
    /// button/slider pairs whose help reads `Assign control. Assign to a MIDI controller, used to
    /// remotely control parameters such as v…`.
    ///
    /// This set is the POSITIVE half of a claim whose other half is an absence, so it is only
    /// usable where the child list was actually read: a strip nobody could read shows no output
    /// slot either.
    static let assignControlHelpKeyword = LabelSet(
        canonical: "assign control",
        variants: ["할당 컨트롤", "コントロールを割り当てる", "Steuerung zuweisen", "Asignar control",
                   "Commande Assignation\u{00A0}", "分配控制"],
        rationale: "Marks an external-MIDI strip's own controller-assignment help. INS_092_AssignControl Title supplies the measured English help and the shipped locale titles; the French trailing NBSP is normalized as in the existing QuickHelp corpus. Absence still requires a readable child list; no additional native locale qualification is claimed.",
        derivedFrom: "logic-canon://quickhelp/QuickHelp/en/INS_092_AssignControl#Title"
    )

    /// Japanese measured 2026-09-06 from the ja-JP arrange-regions census: Logic's help string for
    /// a region reads `リージョンの開始位置は1 bar 、終了位置は2 小節 です, MIDIリージョン. …`.
    ///
    /// Its absence made `get_regions` return an EMPTY enumeration on a Japanese Logic while regions
    /// were plainly there. `AccessibilityChannel+Regions.swift:244` classifies a layout item as a
    /// region iff its help carries one of these, so every Japanese region counted as `nonRegion`:
    /// four separate runs reported `layoutItems: 1, nonRegion: 1, returned_count: 0` where the same
    /// project on an English Logic reported `nonRegion: 0` and one region. The envelope carried no
    /// error and `complete` was true, so it did not look like a failure — it looked like an
    /// arrangement with nothing in it.
    /// The Event List's item-count static text, found by its AXHelp.
    ///
    /// `EventListReadbackCollector` compared `AXHelpers.getHelp($0) == "Number of Items"` -- an
    /// English literal against a localized AXHelp -- so the readback threw `itemCountMissing` in
    /// nine languages. `check-ax-comparisons-use-labelsets.py` could not see it because the help
    /// text arrives as a function PARAMETER rather than a variable assigned from an accessor in
    /// that file; the guard's own docstring names `Region Path` as the kind of finding it exists
    /// for, and it was passing.
    static let eventListItemCountHelp = LabelSet(
        canonical: "Number of Items",
        variants: ["항목 수", "項目数", "Anzahl der Objekte", "Número de ítems",
                   "Nombre d’éléments", "Numero di elementi", "Número de Itens",
                   "项目数", "項目數量"],
        rationale: "Apple's row for the Event List item-count field's AXHelp, read on every MIDI"
            + " readback. Was an English literal compared with `==`.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Number%20of%20Items#value"
    )

    /// The Event List's region-path static text, found by its AXHelp.
    ///
    /// Note the German value carries a trailing colon (`Regionspfad:`) where no other locale does.
    /// That is Apple's own string; matching goes through `.exact`, which trims surrounding
    /// whitespace and compares against every member, so the colon is carried rather than guessed at.
    static let eventListRegionPathHelp = LabelSet(
        canonical: "Region Path",
        variants: ["리전 경로", "リージョンパス", "Regionspfad:", "Ruta del pasaje",
                   "Chemin de la région", "Percorso regione", "Caminho da região",
                   "片段路径", "區段路徑"],
        rationale: "Apple's row for the Event List region-path field's AXHelp. Its absence is what"
            + " `regionPathMissing` reports, and an English-only comparison made that the answer"
            + " in nine languages.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Region%20Path#value"
    )

    /// The plain OK button, as distinct from `saveConfirmationButton`.
    ///
    /// `saveConfirmationButton` bundles `Save` with `OK` because the save-confirmation sheet
    /// offers both. A dialog whose confirm button is OK is a different control, and routing it
    /// through that set would let `Save` confirm a bounce -- a widening nobody asked for. Apple
    /// ships the row; the distinction costs one LabelSet.
    static let okButton = LabelSet(
        canonical: "OK",
        variants: ["확인", "Aceptar", "好"],
        rationale: "Apple's OK row. Seven of the ten locales render `OK` itself, so four distinct"
            + " members cover all ten.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/OK#value"
    )

    /// #1988: the unit Logic writes behind a level, for example `-6.0 dB` on a fader.
    static let levelUnit = LabelSet(
        canonical: "dB",
        variants: ["分貝"],
        rationale: "The unit of a level on a fader. Nine locales write `dB`; Traditional Chinese writes `0.0 分貝` (census 2026-12-12).",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/dB#value"
    )

    /// #1695: The Bounce dialog's file-type popup, matched by its AX title (measured ko-KR 2026-12-08: `파일 유형:`).
    static let bounceFileTypeLabel = LabelSet(
        canonical: "File Type:",
        variants: ["파일 유형:", "ファイルタイプ:", "Dateityp:", "Tipo de archivo:", "Type de fichier\u{00A0}:", "Tipo di file:", "Tipo de arquivo:", "文件类型：", "檔案類型："],
        rationale: "The Bounce dialog's file-type popup, matched by its AX title (measured ko-KR 2026-12-08: `파일 유형:`). Every member is a value of the row Apple keys `100441.title` in Bounce.strings; English lives in the Base.lproj nib under the same key, so the reference is anchored at ko, a locale the row has.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FBounce.strings/ko/100441.title#value"
    )

    /// #1695: The Bounce dialog's bit-depth popup, matched by its AX title (measured ko-KR 2026-12-08: `비트 심도:`).
    static let bounceBitDepthLabel = LabelSet(
        canonical: "Bit Depth:",
        variants: ["비트 심도:", "ビット数:", "Bit-Tiefe:", "Profundidad de bits:", "Profondeur de bit\u{00A0}:", "Profondità bit:", "Profundidade de bits:", "位深度：", "位元深度："],
        rationale: "The Bounce dialog's bit-depth popup, matched by its AX title (measured ko-KR 2026-12-08: `비트 심도:`). Every member is a value of the row Apple keys `100463.title` in Bounce.strings; English lives in the Base.lproj nib under the same key, so the reference is anchored at ko, a locale the row has.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FBounce.strings/ko/100463.title#value"
    )

    /// #1695: The Bounce dialog's sample-rate popup, matched by its AX title (measured ko-KR 2026-12-08: `샘플률:`).
    static let bounceSampleRateLabel = LabelSet(
        canonical: "Sample Rate:",
        variants: ["샘플률:", "サンプルレート:", "Abtastrate:", "Frecuencia de muestreo:", "Fréquence d’échantillonnage\u{00A0}:", "Campionamento:", "Taxa de amostragem:", "采样速率：", "取樣頻率："],
        rationale: "The Bounce dialog's sample-rate popup, matched by its AX title (measured ko-KR 2026-12-08: `샘플률:`). Every member is a value of the row Apple keys `100453.title` in Bounce.strings; English lives in the Base.lproj nib under the same key, so the reference is anchored at ko, a locale the row has.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FBounce.strings/ko/100453.title#value"
    )

    /// #1695: The Bounce dialog's PCM destination row, matched by its checkbox's AXDescription (measured ko-KR 2026-12-08: `비압축`).
    static let bounceUncompressedDestination = LabelSet(
        canonical: "Uncompressed",
        variants: ["비압축", "非圧縮", "Unkomprimiert", "Sin comprimir", "Sans compression", "Non compresso", "Não Comprimido", "未压缩", "未壓縮"],
        rationale: "The Bounce dialog's PCM destination row, matched by its checkbox's AXDescription (measured ko-KR 2026-12-08: `비압축`). #1695 turns this row on and every other destination off. Every member is a value of the row Apple keys `300667.label` in Bounce.strings; English lives in the Base.lproj nib under the same key, so the reference is anchored at ko, a locale the row has.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FBounce.strings/ko/300667.label#value"
    )

    /// #1695: The Bounce dialog's Add to Project checkbox (measured ko-KR 2026-12-08: `프로젝트에 추가`, on by default).
    static let bounceAddToProjectSetting = LabelSet(
        canonical: "Add to Project",
        variants: ["프로젝트에 추가", "プロジェクトに追加", "Zum Projekt hinzufügen", "Añadir al proyecto", "Ajouter au projet", "Aggiungi al progetto", "Adicionar ao Projeto", "添加到项目", "加入計畫案"],
        rationale: "The Bounce dialog's Add to Project checkbox (measured ko-KR 2026-12-08: `프로젝트에 추가`, on by default). #1695 turns it off so a bounce writes a file and does not also change the project. Every member is a value of the row Apple keys `100445.title` in Bounce.strings; English lives in the Base.lproj nib under the same key, so the reference is anchored at ko, a locale the row has.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FBounce.strings/ko/100445.title#value"
    )

    /// #1695: A file-type popup item.
    static let bounceFileTypeWave = LabelSet(
        canonical: "WAVE",
        variants: [],
        rationale: "A file-type popup item. Apple ships it untranslated in every locale. Every member is a value of the row Apple keys `452.title` in Bounce.strings; English lives in the Base.lproj nib under the same key, so the reference is anchored at ko, a locale the row has.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FBounce.strings/ko/452.title#value"
    )

    /// #1695: A file-type popup item.
    static let bounceFileTypeAiff = LabelSet(
        canonical: "AIFF",
        variants: [],
        rationale: "A file-type popup item. Apple ships it untranslated in every locale. Every member is a value of the row Apple keys `451.title` in Bounce.strings; English lives in the Base.lproj nib under the same key, so the reference is anchored at ko, a locale the row has.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FBounce.strings/ko/451.title#value"
    )

    /// #1695: A file-type popup item.
    static let bounceFileTypeCaf = LabelSet(
        canonical: "CAF",
        variants: [],
        rationale: "A file-type popup item. Apple ships it untranslated in every locale. Every member is a value of the row Apple keys `742.title` in Bounce.strings; English lives in the Base.lproj nib under the same key, so the reference is anchored at ko, a locale the row has.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FBounce.strings/ko/742.title#value"
    )

    static let regionHelpKeyword = LabelSet(
        canonical: "region",
        variants: ["리전", "リージョン", "Région", "Pasaje", "Regione", "Região", "片段", "區段"],
        rationale: "Detects an arrange region by its AXHelp string; read-only classifier."
            + " It carried three languages until 2026-09-18, and the failure that caused is NOT a"
            + " refusal: `enumerateRegions` classifies a layout item as a region iff this matches"
            + " its help, so in a language it does not cover the call returns `returned_count: 0,"
            + " complete: true` -- an empty project, stated confidently. Matching is"
            + " diacritic-sensitive, so `region` covered German and Italian by accident and missed"
            + " Spanish, French, Portuguese and both Chinese entirely."
            + " Extended to every locale Logic ships from Apple's `Region` row; German and"
            + " English share `Region`, so eight distinct members cover ten languages."
            + " The first version of this change typed a Spanish-looking `Región` in the"
            + " French slot -- a string Apple does not ship anywhere -- and"
            + " check-labelsets-are-derived.py refused it by name, which is the whole"
            + " reason a derived label cites a row instead of listing what looks right."
            + " Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Region#value"
    )

    // MARK: - Output popup submenus (#291 R2)
    //
    // The two parents `logic_mixer set_output_verified` walks through in a channel strip's output
    // popup. Measured 2026-09-28 on Logic 12.3 (6674), ko and de, on the same strip: the root menu
    // holds a checked echo of the CURRENT output (`Stereo Output` before a change, `버스 1 → Aux 1`
    // after one), `No Output`, an OUTPUT submenu (`출력` / `Ausgang`) that holds `Stereo Output` and
    // the pairs, and a BUS submenu (`버스` / `Bus`). The echo is never a destination, so the parent
    // is what finds `Stereo Output`. Both are matched whole.

    /// The output popup's Bus submenu title (#291 R2).
    ///
    /// Logic.framework's row and not MAMixer's: MAMixer keeps English `Bus` for ko, and the ko
    /// popup draws `버스`. The entries inside are not matched against this set; they are `Bus %d`
    /// labels, read by `RoutingGraphPublication.classifyOutputLabel`.
    static let outputPopupBusSubmenuTitle = LabelSet(
        canonical: "Bus",
        variants: ["버스", "バス", "总线", "匯流排"],
        rationale: "Names the output popup's Bus submenu, the parent a bus entry is chosen under by"
            + " `logic_mixer set_output_verified`; a same-titled item elsewhere in the popup is never"
            + " a candidate. Ten locales derived on 2026-09-28 from Apple's row; ko and de measured"
            + " the same day. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Bus#value"
    )

    /// The output popup's Output submenu title (#291 R2): `출력` in ko, `Ausgang` in de.
    ///
    /// NOT `physicalOutputLabelPrefix`'s row. That set cites `Output#mix`, whose German value is
    /// `Output`; the German popup draws `Ausgang` for this submenu AND for the pair entries inside
    /// it (`Ausgang 3-4`), and a German strip routed to that pair describes its output slot the
    /// same way. MAMixer's `Output` row and Logic.framework's agree in all ten locales; the
    /// Mixer's is cited because the popup is the Mixer's. The pair entries are not matched as text
    /// at all: Apple ships no `Ausgang %d-%d`, so Logic builds them at run time and they are parsed
    /// for their port numbers instead (`OutputAssignment.pairPorts(ofRuntimeLabel:)`).
    static let outputPopupOutputSubmenuTitle = LabelSet(
        canonical: "Output",
        variants: ["Ausgang", "Salida", "Sortie", "Uscita", "出力", "출력", "Saída", "输出", "輸出"],
        rationale: "Names the output popup's Output submenu, the parent a physical output pair is"
            + " chosen under by `logic_mixer set_output_verified`; the root menu's own"
            + " `Stereo Output` is never a candidate. Ten locales derived on 2026-09-28 from Apple's"
            + " row, which Logic.framework's `Output` row equals in every locale; ko and de"
            + " measured the same day. Checked offline by Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FMAMixer.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Output#value",
        alsoDerivedFrom: [
            "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Output#value",
        ]
    )

    /// The word before the ports on a strip's output slot once a physical pair is chosen: the menu entry and the new
    /// Mixer strip say `Output 3-4`, the slot says `Out 3-4`. Read by `OutputAssignment.pairPorts(ofRuntimeLabel:)`.
    static let outputSlotShortTitle = LabelSet(
        canonical: "Out",
        variants: ["출력", "アウト", "Salida", "Sortie", "In uscita", "出", "縮小"],
        rationale: "The short form of a physical output pair on a channel strip's output slot, measured live on"
            + " Logic Pro 13.0.1 (en) on 2026-12-29 as `Out 3-4` after Output > Output 3-4 was chosen. The other"
            + " locales are Logic.framework's `Out` row; German and Portuguese ship the English value. Only a pair of"
            + " ports after it is read, so the word alone never names a destination. Checked offline by"
            + " Scripts/check-labelsets-are-derived.py.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Out#value"
    )

    static let showMixerMenuPath = MenuPath(bar: viewMenuBar, item: showMixerMenuItem)
    static let showStepInputKeyboardMenuPath = MenuPath(
        bar: windowMenuBar,
        item: showStepInputKeyboardMenuItem,
        itemMode: .contains
    )
    static let editUndoMenuPath = MenuPath(bar: editMenuBar, item: undoMenuItemPrefix, itemMode: .template)
    // #864: no Redo label set. The row's wording changes with the undo stack; `AccessibilityChannel.runUndo`
    // finds both rows by their AXIdentifier (`undo:`, `redo:`).

    /// #304: the complete, measured application-menu path. This deliberately does not name the
    /// six disabled region-tempo actions or `Open Smart Tempo Editor`: neither surface was opened
    /// or measured, so callers must refuse them rather than turn a plausible translation into a
    /// menu target.
    static let showTempoListMenuPath = [
        editMenuBar,
        tempoMenuItem,
        showTempoListMenuItem,
    ]

    static func elementMatches(
        _ element: AXUIElement,
        _ labels: LabelSet,
        mode: MatchMode = .exact,
        runtime: AXHelpers.Runtime
    ) -> Bool {
        labels.matches(AXHelpers.getTitle(element, runtime: runtime), mode: mode)
            || labels.matches(AXHelpers.getDescription(element, runtime: runtime), mode: mode)
    }

    static func findMenuBarItem(
        in menuBar: AXUIElement,
        matching labels: LabelSet,
        runtime: AXHelpers.Runtime
    ) -> AXUIElement? {
        AXHelpers.getChildren(menuBar, runtime: runtime).first {
            elementMatches($0, labels, runtime: runtime)
        }
    }

    static func findMenuItem(
        under menuBarItem: AXUIElement,
        matching labels: LabelSet,
        mode: MatchMode = .exact,
        maxDepth: Int = 5,
        runtime: AXHelpers.Runtime
    ) -> AXUIElement? {
        AXHelpers.findAllDescendants(
            of: menuBarItem,
            role: kAXMenuItemRole as String,
            maxDepth: maxDepth,
            runtime: runtime
        ).first {
            elementMatches($0, labels, mode: mode, runtime: runtime)
        }
    }

    static func findDescendant(
        of element: AXUIElement,
        role: String,
        matching labels: LabelSet,
        mode: MatchMode = .exact,
        maxDepth: Int = 5,
        runtime: AXHelpers.Runtime
    ) -> AXUIElement? {
        AXHelpers.findAllDescendants(of: element, role: role, maxDepth: maxDepth, runtime: runtime).first {
            elementMatches($0, labels, mode: mode, runtime: runtime)
        }
    }

    /// What a lookup found AND how many candidates it had to choose between.
    ///
    /// `findDescendant` above returns the first match in traversal order and says nothing about the
    /// rest. When it is right, nothing records that it was right for a reason rather than by luck —
    /// and that silence is the defect, not the choosing. Measured on one arrange window,
    /// `AXDescription` "Control Bar" matches two elements, "Library" four, "Event" three; a lookup
    /// for any of them returns something plausible either way.
    ///
    /// `candidates` is the whole point. `1` is a fact a later reader can weigh. Absence is not.
    /// The counting contract lives in `AXHelpers`, the layer both census forms sit on. It was
    /// declared here first, when only the label-matching form existed; giving the identifier form
    /// its own copy would have produced two structs that mean the same thing and drift apart.
    typealias Census = AXHelpers.Census

    /// Every match, with the count, so a caller can refuse ambiguity instead of inheriting
    /// traversal order. Deliberately additive: `findDescendant` keeps its behaviour, and adoption is
    /// counted rather than forced, because flipping every call site at once would turn a census into
    /// a wall of red and the next move after that is somebody deleting the check.
    static func censusDescendant(
        of element: AXUIElement,
        role: String,
        matching labels: LabelSet,
        mode: MatchMode = .exact,
        maxDepth: Int = 5,
        outsideContentTables: Bool = false,
        runtime: AXHelpers.Runtime
    ) -> Census {
        let hits = AXHelpers.findAllDescendants(
            of: element, role: role, maxDepth: maxDepth, outsideContentTables: outsideContentTables, runtime: runtime
        ).filter { elementMatches($0, labels, mode: mode, runtime: runtime) }
        return Census(element: hits.count == 1 ? hits[0] : nil, candidates: hits.count, matches: hits)
    }

    /// Status-preserving counterpart to `censusDescendant` for a localized
    /// label lookup. It is deliberately additive: ordinary read-only callers
    /// keep the historical best-effort census, while a caller using a menu item
    /// as write authority can refuse an unreadable title or description rather
    /// than reporting that item as missing.
    static func censusDescendantResult(
        of element: AXUIElement,
        role: String,
        matching labels: LabelSet,
        mode: MatchMode = .exact,
        maxDepth: Int = 5,
        outsideContentTables: Bool = false,
        runtime: AXHelpers.Runtime
    ) -> Result<Census, AXHelpers.AXStatusError> {
        let roleCensus: AXHelpers.Census
        switch AXHelpers.censusDescendantResult(
            of: element,
            role: role,
            maxDepth: maxDepth,
            runtime: runtime, leafRoles: outsideContentTables ? AXHelpers.contentTableRoles : []
        ) {
        case let .success(observed):
            roleCensus = observed
        case let .failure(error):
            return .failure(error)
        }

        var hits: [AXUIElement] = []
        var firstLabelReadFailure: AXHelpers.AXStatusError?
        for candidate in roleCensus.matches {
            switch elementMatchesResult(candidate, labels, mode: mode, runtime: runtime) {
            case .success(true):
                hits.append(candidate)
            case .success(false):
                continue
            case let .failure(error):
                firstLabelReadFailure = firstLabelReadFailure ?? error
            }
        }
        if hits.isEmpty, let firstLabelReadFailure {
            return .failure(firstLabelReadFailure)
        }
        return .success(Census(
            element: hits.count == 1 ? hits[0] : nil,
            candidates: hits.count,
            matches: hits
        ))
    }

    /// Status-preserving single-candidate matching. Action callers proving uniqueness
    /// must check every possible competitor, including failures beside a readable hit.
    static func elementMatchesResult(
        _ element: AXUIElement,
        _ labels: LabelSet,
        mode: MatchMode = .exact,
        runtime: AXHelpers.Runtime
    ) -> Result<Bool, AXHelpers.AXStatusError> {
        var firstReadFailure: AXHelpers.AXStatusError?
        let title: String?
        switch stringAttributeResult(element, kAXTitleAttribute as String, runtime: runtime) {
        case let .success(observed):
            title = observed
        case let .failure(error):
            firstReadFailure = error
            title = nil
        }
        if labels.matches(title, mode: mode) {
            return .success(true)
        }

        let description: String?
        switch stringAttributeResult(element, kAXDescriptionAttribute as String, runtime: runtime) {
        case let .success(observed):
            description = observed
        case let .failure(error):
            firstReadFailure = firstReadFailure ?? error
            description = nil
        }
        if labels.matches(description, mode: mode) {
            return .success(true)
        }
        if let firstReadFailure {
            return .failure(firstReadFailure)
        }
        return .success(false)
    }

    private static func stringAttributeResult(
        _ element: AXUIElement,
        _ attribute: String,
        runtime: AXHelpers.Runtime
    ) -> Result<String?, AXHelpers.AXStatusError> {
        let read: Result<String?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
            element,
            attribute,
            runtime: runtime
        )
        switch read {
        case let .success(value):
            return .success(value)
        case let .failure(error) where error.isDefinitiveAbsence:
            return .success(nil)
        case let .failure(error):
            return .failure(error)
        }
    }

    /// Every `LabelSet` declared above, for callers that need to ask "does the product recognise
    /// this string at all" rather than "does it match this particular set".
    ///
    /// Hand-maintained, and `AXLocalePolicyCoverageTests` fails when it diverges from the
    /// declarations — the same treatment the selector/operation map gets, for the same reason.
    ///
    /// An omission here OVER-redacts an AX snapshot: a label the product knows would be recorded as
    /// a shape instead of verbatim. That is the safe direction and it is why this list being a copy
    /// is tolerable at all; the unsafe direction is not reachable from a missing entry.
    static let allLabelSets: [LabelSet] = [
        sideChainCaption,
        flexToggle,
        flexPitchMode,
        mutedRegionDescription,
        sendButtonPlaceholder,
        externalMIDILane,
        positionBar,
        positionBars,
        positionBeat,
        positionBeats,
        positionDivision,
        positionDivisions,
        positionTick,
        positionTicks,
        chordTrackGlobalTracksMenuItem,
        chordTrackMenuItem,
        showChordTrackMenuItem,
        hideChordTrackMenuItem,
        chordTrackLane,
        chordTrackCreateChordButton,
        chordTrackChordContainer,
        chordTrackNoChordMenuItem,
        chordTrackChordGroupFormat,
        chordEditorRootNote,
        chordEditorBassNote,
        chordEditorBassNone,
        chordEditorChordTypes,
        chordEditorExtensions,
        chordQualityMajor,
        chordQualityMinor,
        chordQualitySus2,
        chordQualitySus4,
        chordQualityAugmented,
        chordQualityDiminished,
        chordExtensionMajor7,
        keyCommandsWindowTitle,
        recordArmKeyCommandName,
        midiCommandRegionLoop,
        midiCommandRegionStart,
        midiCommandRegionEnd,
        midiCommandBounceInPlace,
        metronomeClickKeyCommandName,
        keyCommandsControlSurfaceColumnTitle,
        learnByKeyLabelCheckbox,
        learnNewAssignmentControl,
        viewMenuBar,
        pluginWindowViewSwitcher,
        pluginWindowControlsViewMenuItem,
        pluginWindowEditorViewMenuItem,
        showMixerMenuItem,
        mixerMenuShowDirection, mixerMenuHideDirection,
        windowMenuBar,
        hideAllPluginWindowsMenuItem,
        showStepInputKeyboardMenuItem,
        stepInputKeyboardWindowTitle,
        eventListColumnL,
        eventListColumnM,
        eventListColumnPosition,
        eventListColumnStatus,
        eventListColumnChannel,
        eventListColumnNumber,
        eventListColumnValue,
        eventListColumnLengthInfo,
        eventListFilterNotes,
        eventListFilterProgramChange,
        eventListFilterPitchBend,
        eventListFilterController,
        eventListFilterAftertouch,
        eventListFilterPolyAftertouch,
        eventListFilterSystemExclusive,
        eventListFilterAdditionalInfo,
        eventListColumnName,
        mixerStripNameField,
        eventListColumnTrack,
        eventListColumnLength,
        eventPositionAsTimeMenuItem,
        projectSettingsMenuItem,
        projectSettingsWindowTitle,
        smartTempoSettingsMenuItem,
        projectTempoModeLabel,
        regionGeneral,
        regionMore,
        regionFlex,
        regionSmartTempo,
        regionExpanded,
        regionCollapsed,
        deleteManualFlexMarkers,
        regionTempoOff,
        regionTempoOn,
        regionAlignBars,
        regionAlignBeats,
        keepProjectTempo,
        adaptProjectTempo,
        automaticProjectTempo,
        fileMenuBar,
        newProjectMenuItem,
        projectChooserWindowTitle,
        projectChooserCommitButton,
        projectChooserEmptyProjectLabel,
        applicationMenuBarItem,
        controlSurfacesMenuItem,
        controlSurfaceSetupMenuItem,
        controlSurfaceSettingsMenuItem,
        controlSurfaceSetupWindowTitle,
        controlSurfaceNewMenuButton,
        controlSurfaceInstallMenuItem,
        controlSurfaceInstallWindowTitle,
        controlSurfaceAddButton,
        oscConnectAlertButton,
        controlSurfaceOutputPortLabel,
        controlSurfaceInputPortLabel,
        controlSurfaceModelLabel,
        exportMenuItem,
        allTracksAsAudioFilesMenuItem,
        allMIDITracksAsMIDIFileMenuItem,
        editRepeatMenuItem,
        editRepeatOnceMenuItem,
        editSplitMenuItem,
        editSplitAtPlayheadMenuItem,
        bounceRegionsInPlaceMenuItem,
        tracksAutomationButtonHelp,
        openStepEditorMenuItem,
        stepEditorWindowTitle,
        pianoRollEditorTab,
        scoreEditorTab,
        tracksFunctionsControl,
        tracksFunctionsControlFullName,
        normalizeRegionGainMenuItem,
        editBounceOrJoinMenuItem,
        editJoinMenuItem,
        trackOtherMenuItem,
        newTrackWithDuplicateSettingsMenuItem,
        oneFilePerTrackPopupValue,
        stemExportCommitButton,
        stemExportDismissButton,
        stemExportProgressWindowTitle,
        editMenuBar,
        navigateMenuBar,
        assignTrackColor, colorsWindowMenuItem, trackColorWindow,
        trackMenuBar,
        toggleHideViewMenuItem,
        trackHideControl,
        sortTracksByMenuItem,
        sortTracksByMIDIChannelMenuItem,
        sortTracksByAudioChannelMenuItem,
        sortTracksByOutputChannelMenuItem,
        sortTracksByInstrumentNameMenuItem,
        sortTracksByTrackNameMenuItem,
        sortTracksByUsedMenuItem,
        sortTracksByCreationDateMenuItem,
        saveAsMenuItem,
        savePanelWindowTitle,
        savePanelPackageRadio,
        savePanelFolderRadio,
        bounceMenuItem,
        projectOrSectionMenuItem,
        importMenuItem,
        midiFileMenuItem,
        moveMenuItem,
        toFocusedTrackMenuItem,
        toPlayheadMenuItem,
        setLocatorsMenuItem,
        goToMenuItem,
        goToPositionMenuItem,
        openMarkerListMenuItem,
        openMarkerTextMenuItem,
        createMarkerMenuItem,
        renameMarkerMenuItem,
        playheadThumb,
        createMIDIRegionMenuItem,
        newSoftwareInstrumentTrackMenuItem,
        newAudioTrackMenuItem,
        newSessionPlayerTrackMenuItem,
        newExternalMIDITrackMenuItem,
        renameTrackMenuItem,
        renameTrackMenuItem,
        deleteTrackMenuItem,
        createTrackStackMenuItem,
        flattenStackMenuItem,
        folderStackRadio,
        summingStackRadio,
        mixerTrackStackSwitch,
        catchPlayheadToggle,
        markerListEditMenuButton,
        markerListNumberOfItemsLabel,
        markerListDeleteMenuItem,
        undoMenuItemPrefix,
        undoPluginInsertMenuItem,
        tempoMenuItem,
        showTempoListMenuItem,
        tempoListSegment,
        tempoListColumnTempo,
        tempoListColumnSMPTEPosition,
        tempoListNumberOfItemsLabel,
        goToPositionDialogTitle,
        cancelButton,
        createButton,
        newTrackSheetDescription,
        deleteTracksPrimaryButton,
        saveConfirmationButton,
        transportCountInControl,
        pluginFormatStereo,
        pluginFormatMono,
        pluginFormatMonoToStereo,
        pluginFormatDualMono,
        pluginMenuAudioUnits,
        pluginMenuAudioUnitsManufacturerItem,
        pluginMenuUtility,
        transportPlayControl,
        transportRecordControl,
        transportCycleControl,
        transportMetronomeControl,
        transportAutopunchControl,
        transportRecordArmExclusion,
        tempoFieldLabel,
        playheadPositionFieldLabel,
        playheadPositionGroupLabel,
        controlBarGroupLabel,
        barSliderLabel,
        beatSliderLabel,
        subdivisionSliderLabel,
        tickSliderLabel,
        keySignaturePopupLabel,
        displayModePopupLabel,
        beatsDisplayModeItem,
        beatsUnitWord,
        tempoSliderLabel,
        tempoSliderContainsLabel,
        horizontalZoomSlider,
        verticalZoomSlider,
        arrangeWindowTitleSuffix,
        trackMuteButton,
        trackSoloButton,
        trackRecordButton,
        trackRecordEnableCheckbox,
        trackRecordEnableRecording,
        trackInputMonitoringButton,
        automationModeContext,
        automationModeWrite,
        automationModeTrim,
        automationModeTouch,
        automationModeLatch,
        automationModeRead,
        automationModeOff,
        settingPopupValue,
        markerContainerKeywords,
        patchBrowserMore,
        patchBrowserSortBy,
        patchBrowserName,
        patchBrowserRelevance,
        patchBrowserAscending,
        patchBrowserDescending,
        patchBrowserAll,
        patchBrowserInstruments,
        patchBrowserEffects,
        patchBrowserLoops,
        patchBrowserPresets,
        patchBrowserSearch,
        patchBrowserCancel,
        patchBrowserClear,
        patchBrowserSoundLibrary,
        patchBrowserAdd,
        patchBrowserSetting,
        browserMenuItem,
        showBrowserMenuItem,
        hideBrowserMenuItem,
        showLibraryMenuItem,
        libraryPanelLabel,
        transportContainerMetadata,
        transportStopControl,
        transportRewindControl,
        transportForwardControl,
        transportKeywordFalseFriends,
        mixerInspectorContext,
        mixerNamedElement,
        mixerBounceButton, mixerAssignKnob, mixerComponentsMenu,
        mixerGroupPopup, mixerSendButton, mixerMIDISlot, mixerInsertBar, mixerMasteringAssistant, mixerSendKnob, mixerLibraryIndicator,
        controlBarMixerToggle, mixerCreateAuxiliaryChannelStrip, mixerAppendTracksForSelectedStrips, mixerChannelModeControl, mixerGainReductionMeterControl, mixerPeakLevelMeter, sideChainPopupHelp,
        mixerPresentationSingle, mixerPresentationTracks, mixerPresentationAll, mixerScrollToMenuItem, mixerScrollToOutputsMenuItem,
        mixerTypeFilterAudio, mixerTypeFilterInstrument, mixerSoftwareInstrument, mixerStripTypeNumberLabel, mixerTypeFilterAux, mixerTypeFilterBus,
        mixerTypeFilterInput, mixerTypeFilterOutput, mixerTypeFilterMasterVCA, mixerTypeFilterMIDI,
        sliderSendHint,
        sliderZoomHint,
        sliderVolumeHint,
        sliderPanHint,
        pluginBypassControl,
        pluginEditorBypassControl,
        pluginSlotOpenControl,
        pluginSlotListControl,
        pluginSlotNoPluginMenuItem,
        menuActionNameFragment,
        cycleRangeLabel,
        cycleRangeStart,
        cycleRangeEnd,
        regionBarsSentence,
        pluginWindowSmartControlsControl,
        pluginAutomationLabelExact,
        pluginAutomationLabelSubstring,
        audioPluginSlotLabel,
        sendOrIOControlLabel,
        nonInsertButtonText,
        trackTypeGMDevice,
        trackTypeAudio,
        trackTypeInstrument,
        trackTypeDrummer,
        trackTypeExternalMIDI,
        trackTypeAux,
        trackTypeBus,
        trackTypeMaster,
        headerPanHint,
        midiImportPanelTitle,
        midiImportCommitButton,
        midiImportDeclineTempoButton,
        midiImportTempoAlertText,
        trackHiddenViewControl,
        trackHeadersDescription,
        eventListTab,
        projectPickerWindow,
        trackContentExplicit,
        trackContentGeneric,
        regionKindDrummer,
        regionKindMidi,
        regionKindAudio,
        outputSlotHelpKeyword,
        masterStripDimButton,
        inputSlotHelpKeyword,
        sendSlotHelpKeyword,
        sendLevelKnobHelpKeyword,
        stereoOutputLabel,
        noOutputLabel,
        markerListWindowTitle,
        markerCellPlaceholder,
        mixerEQButton,
        noSendMenuItem,
        postPanMenuItem,
        preFaderMenuItem,
        postFaderMenuItem,
        independentPanMenuItem,
        unassignedInputSlotLabel,
        noInputMenuLabel,
        busOutputLabelPrefix,
        physicalOutputLabelPrefix,
        midiEffectSlotHelpKeyword,
        inspectorChannelStripHelpPrefix,
        assignControlHelpKeyword,
        okButton,
        levelUnit,
        bounceFileTypeLabel,
        bounceBitDepthLabel,
        bounceSampleRateLabel,
        bounceUncompressedDestination,
        bounceAddToProjectSetting,
        bounceFileTypeWave,
        bounceFileTypeAiff,
        bounceFileTypeCaf,
        eventListItemCountHelp,
        eventListRegionPathHelp,
        regionHelpKeyword,
        outputPopupBusSubmenuTitle,
        outputPopupOutputSubmenuTitle,
        outputSlotShortTitle,
        quantizeModePopupValue,
        quantizeGridWholeNote,
        quantizeGridHalfNote,
        quantizeGridQuarterNote,
        quantizeGridEighthNote,
        quantizeGridSixteenthNote,
        quantizeGridThirtySecondNote,
        quantizeGridSixtyFourthNote,
        quantizeGridQuarterTriplet,
        quantizeGridEighthTriplet,
        quantizeGridSixteenthTriplet,
        systemOverloadAlertText,
    ]
}
// #1094: the Region inspector's Quantize row. Measured in Korean on 2026-10-03 with one MIDI region
// selected (lpm-evidence/1094/explore2-ko.json): one AXRow holds two AXPopUpButtons with no AXTitle or
// AXDescription -- the quantize-mode pop-up, whose AXValue is the row `Quantize` (its menu: Classic and
// Smart Quantize), and to its right the value pop-up, whose AXValue and menu items are the grid rows below
// (Off before a grid is chosen). Each set's variants are that row's values in Logic's other nine languages.
extension AXLocalePolicy {
    static let quantizeModePopupValue = LabelSet(
        canonical: "Quantize",
        variants: ["퀀타이즈", "クオンタイズ", "Quantisieren", "Cuantizar", "Quantifier", "Quantizza", "Quantizar", "量化"],
        rationale: "The Region inspector's quantize-mode pop-up shows this row as its value while Classic Quantize is chosen; it carries no AXTitle or AXDescription, so its value names it. Read off a Korean Logic on 2026-10-03 (lpm-evidence/1094/explore2-ko.json); the other languages are this row's values in Logic.framework.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Quantize#value"
    )

    static let quantizeGridWholeNote = LabelSet(
        canonical: "1/1 Note",
        variants: ["온음표", "1/1 - 音符", "Redonda", "Nota da 1/1", "Semibreve", "全音符", "1 分音符"],
        rationale: "The Region inspector's quantize value pop-up offers this row as a menu item and shows it as its value once chosen; the edit.quantize grid 1/1. The Korean item was read on 2026-10-03 (lpm-evidence/1094/explore2-ko.json); the other languages are this row's values in Logic.framework.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/1%2F1%20Note#value"
    )

    static let quantizeGridHalfNote = LabelSet(
        canonical: "1/2 Note",
        variants: ["2분음표", "1/2 - 音符", "Blanca", "Nota da 1/2", "Mínima", "2 分音符"],
        rationale: "The Region inspector's quantize value pop-up offers this row as a menu item and shows it as its value once chosen; the edit.quantize grid 1/2. The Korean item was read on 2026-10-03 (lpm-evidence/1094/explore2-ko.json); the other languages are this row's values in Logic.framework.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/1%2F2%20Note#value"
    )

    static let quantizeGridQuarterNote = LabelSet(
        canonical: "1/4 Note",
        variants: ["4분음표", "1/4 - 音符", "Negra", "Nota da 1/4", "Semínima", "1/4 音符", "4 分音符"],
        rationale: "The Region inspector's quantize value pop-up offers this row as a menu item and shows it as its value once chosen; the edit.quantize grid 1/4. The Korean item was read on 2026-10-03 (lpm-evidence/1094/explore2-ko.json); the other languages are this row's values in Logic.framework.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/1%2F4%20Note#value"
    )

    static let quantizeGridEighthNote = LabelSet(
        canonical: "1/8 Note",
        variants: ["8분음표", "1/8 -音符", "Corchea", "Nota da 1/8", "Colcheia", "1/8 音符", "8 分音符"],
        rationale: "The Region inspector's quantize value pop-up offers this row as a menu item and shows it as its value once chosen; the edit.quantize grid 1/8. The Korean item was read on 2026-10-03 (lpm-evidence/1094/explore2-ko.json); the other languages are this row's values in Logic.framework.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/1%2F8%20Note#value"
    )

    static let quantizeGridSixteenthNote = LabelSet(
        canonical: "1/16 Note",
        variants: ["16분음표", "1/16 -音符", "Semicorchea", "Nota da 1/16", "Semicolcheia", "1/16 音符", "16 分音符"],
        rationale: "The Region inspector's quantize value pop-up offers this row as a menu item and shows it as its value once chosen; the edit.quantize grid 1/16. The Korean item was read on 2026-10-03 (lpm-evidence/1094/explore2-ko.json); the other languages are this row's values in Logic.framework.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/1%2F16%20Note#value"
    )

    static let quantizeGridThirtySecondNote = LabelSet(
        canonical: "1/32 Note",
        variants: ["32분음표", "1/32 -音符", "Fusa", "Nota da 1/32", "1/32 音符", "32 分音符"],
        rationale: "The Region inspector's quantize value pop-up offers this row as a menu item and shows it as its value once chosen; the edit.quantize grid 1/32. The Korean item was read on 2026-10-03 (lpm-evidence/1094/explore2-ko.json); the other languages are this row's values in Logic.framework.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/1%2F32%20Note#value"
    )

    static let quantizeGridSixtyFourthNote = LabelSet(
        canonical: "1/64 Note",
        variants: ["64분음표", "1/64 - 音符", "Semifusa", "Nota da 1/64", "1/64 音符", "64 分音符"],
        rationale: "The Region inspector's quantize value pop-up offers this row as a menu item and shows it as its value once chosen; the edit.quantize grid 1/64. The Korean item was read on 2026-10-03 (lpm-evidence/1094/explore2-ko.json); the other languages are this row's values in Logic.framework.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/1%2F64%20Note#value"
    )

    static let quantizeGridQuarterTriplet = LabelSet(
        canonical: "1/4 Triplet (1/6)",
        variants: ["셋잇단 4분음표(1/6)", "1/4 - 3連符（1/6）", "1/4 Triole (1/6)", "Tresillo de negras", "Triolet 1/4 (1/6)", "Terzina da 1/4 (1/6)", "Tercina de Semínimas (1/6)", "4 分三连音符 (1/6)", "1/4 三連音（1/6）"],
        rationale: "The Region inspector's quantize value pop-up offers this row as a menu item and shows it as its value once chosen; the edit.quantize grid 1/4T. The Korean item was read on 2026-10-03 (lpm-evidence/1094/explore2-ko.json); the other languages are this row's values in Logic.framework.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/1%2F4%20Triplet%20%281%2F6%29#value"
    )

    static let quantizeGridEighthTriplet = LabelSet(
        canonical: "1/8 Triplet (1/12)",
        variants: ["셋잇단 8분음표(1/12)", "1/8 - 3連符（1/12）", "1/8 Triole (1/12)", "Tresillo de corcheas", "Triolet 1/8 (1/12)", "Terzina da 1/8 (1/12)", "Tercina de Colcheias (1/12)", "8 分三连音符 (1/12)", "1/8 三連音（1/12）"],
        rationale: "The Region inspector's quantize value pop-up offers this row as a menu item and shows it as its value once chosen; the edit.quantize grid 1/8T. The Korean item was read on 2026-10-03 (lpm-evidence/1094/explore2-ko.json); the other languages are this row's values in Logic.framework.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/1%2F8%20Triplet%20%281%2F12%29#value"
    )

    static let quantizeGridSixteenthTriplet = LabelSet(
        canonical: "1/16 Triplet (1/24)",
        variants: ["셋잇단 16분음표(1/24)", "1/16 - 3連符（1/24）", "1/16 Triole (1/24)", "Tresillo de semicorcheas", "Triolet 1/16 (1/24)", "Terzina da 1/16 (1/24)", "Tercina de Semicolcheias (1/24)", "16 分三连音符 (1/24)", "1/16 三連音（1/24）"],
        rationale: "The Region inspector's quantize value pop-up offers this row as a menu item and shows it as its value once chosen; the edit.quantize grid 1/16T. The Korean item was read on 2026-10-03 (lpm-evidence/1094/explore2-ko.json); the other languages are this row's values in Logic.framework.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/1%2F16%20Triplet%20%281%2F24%29#value"
    )

    /// #1602: Logic's System Overload alert text, `heading\nbody`, as Apple ships it in the three
    /// Logic.framework rows keyed `System Overload\n...`. The alert carries no identifier; `AXLogicProElements.knownAlert` compares the
    /// dialog's text against each value's first line, the heading, by prefix.
    static let systemOverloadAlertText = LabelSet(
        canonical: "System Overload\nThe audio engine was unable to process all required data in time.",
        variants: ["시스템 과부하\n오디오 엔진이 필요한 모든 데이터를 제시간에 처리할 수 없습니다.", "システムが過負荷です\nオーディオエンジンで、必要なデータの一部を時間内に処理できませんでした。", "Systemüberlastung\nDie Audio-Engine konnte nicht alle Daten in der vorgegebenen Zeit verarbeiten.", "Sobrecarga del sistema\nEl motor de audio no ha podido procesar a tiempo todos los datos necesarios a tiempo.", "Surcharge du système\nLe moteur audio n’a pas pu traiter toutes les données requises dans les temps.", "Sistema sovraccarico\nIl motore audio non è stato in grado di elaborare in tempo tutti i dati richiesti.", "Sobrecarga do sistema\nO mecanismo de áudio não pôde processar todos os dados necessários a tempo.", "系统过载\n音频引擎未能及时处理所有需要的数据。", "系統超載\n音訊引擎無法及時處理所有需要的資料。", "System Overload\nThe audio engine was unable to process all required data in time.\n\nYou can try either increasing the I/O buffer size or changing the Multithreading option in Logic Pro > Settings > Audio > Devices.", "System Overload\nThe audio engine was unable to process all required data in time.\n\nYou can try increasing the I/O buffer size, or changing the Multithreading option in Logic Pro > Settings > Audio > Devices, or set the ReWire Behavior to Off if not needed.", "시스템 과부하\n오디오 엔진이 필요한 모든 데이터를 제시간에 처리할 수 없습니다.\n\nLogic Pro > 설정 > 오디오 > 기기에서 I/O 버퍼 크기를 늘리거나 멀티 스레드 옵션을 변경할 수 있습니다.", "시스템 과부하\n오디오 엔진이 필요한 모든 데이터를 제시간에 처리할 수 없습니다.\n\nLogic Pro > 설정 > 오디오 > 기기에서 I/O 버퍼 크기를 늘리거나 멀티 스레드 옵션을 변경할 수 있으며, 필요 없는 경우 ReWire 동작을 끔으로 설정할 수 있습니다.", "システムが過負荷です\nオーディオエンジンが、必要なデータの一部を時間内に処理できませんでした。\n\nI/Oバッファサイズを大きくしたり、“Logic Pro”＞“設定”＞“オーディオ”＞“デバイス”で“マルチスレッド処理”オプションを変更したりしてみてください。", "システムが過負荷です\nオーディオエンジンが、必要なデータの一部を時間内に処理できませんでした。\n\nI/Oバッファサイズを大きくしたり、“Logic Pro”＞“設定”＞“オーディオ”＞“デバイス”で“マルチスレッド処理”オプションを変更したり、“ReWireの動作”が不要な場合はオフにしたりしてみてください。", "Systemüberlastung\nDie Audio-Engine konnte nicht alle Daten in der vorgegebenen Zeit verarbeiten.\n\nDu kannst versuchen, entweder die I/O-Puffergröße zu vergrößern oder die Option für Multithreading unter „Logic Pro“ > „Einstellungen“ > „Audio“ > „Geräte“ zu ändern.", "Systemüberlastung\nDie Audio-Engine konnte nicht alle Daten in der vorgegebenen Zeit verarbeiten.\n\nDu kannst versuchen, die I/O-Puffergröße zu vergrößern, die Option für Multithreading unter „Logic Pro“ > „Einstellungen“ > „Audio“ > „Geräte“ zu ändern oder das ReWire-Verhalten bei Bedarf zu deaktivieren.", "Sobrecarga del sistema\nEl motor de audio no ha podido procesar todos los datos necesarios a tiempo.\n\nPrueba a aumentar el tamaño del búfer de E/S o a cambiar la opción Multiprocesamiento en Logic Pro > Ajustes > Audio > Dispositivos.", "Sobrecarga del sistema\nEl motor de audio no ha podido procesar todos los datos necesarios a tiempo.\n\nPrueba a aumentar el tamaño del búfer de E/S, cambiar la opción Multiprocesamiento en Logic Pro > Ajustes > Audio > Dispositivos o establecer la opción “Comportamiento ReWire” en Desactivado si no se necesita.", "Surcharge du système\nLe moteur audio n’est pas parvenu à traiter toutes les données requises dans les temps.\n\nVous pouvez essayer d’augmenter la taille de mémoire-tampon d’E/S ou de modifier l’option Multithreading (dans Logic Pro > Réglages > Audio > Périphériques).", "Surcharge du système\nLe moteur audio n’est pas parvenu à traiter toutes les données requises dans les temps.\n\nVous pouvez essayer d’augmenter la taille de mémoire-tampon d’E/S, de modifier l’option Multithreading (dans Logic Pro > Réglages > Audio > Périphériques) ou de régler l’option « Comportement ReWire » sur Désactivé si vous ne l’utilisez pas.", "Sistema sovraccarico\nIl motore audio non è stato in grado di elaborare in tempo tutti i dati richiesti.\n\nPuoi provare ad aumentare la dimensione del buffer I/O o modificare l’opzione “Multithreading” in Logic Pro > Impostazioni > Audio > Dispositivi.", "Sistema in sovraccarico\nIl motore audio non è stato in grado di elaborare in tempo tutti i dati richiesti.\n\nPuoi provare ad aumentare la dimensione del buffer I/O, modificare l’opzione “Multithreading” in Logic Pro > Impostazioni > Audio > Dispositivi o impostare “Comportamento ReWire” su “Non attivo”, se non è necessario usarlo.", "Sobrecarga do sistema\nO mecanismo de áudio não conseguiu processar todos os dados necessários a tempo.\n\nAumente o tamanho do buffer de E/S ou altere a opção Multithreading em Logic Pro > Ajustes > Áudio > Dispositivos.", "Sobrecarga do sistema\nO mecanismo de áudio não conseguiu processar todos os dados necessários a tempo.\n\nAumente o tamanho do buffer de E/S, altere a opção Multithreading em Logic Pro > Ajustes > Áudio > Dispositivos ou desative a opção Comportamento do ReWire caso ela seja desnecessária.", "系统过载\n音频引擎未能及时处理所有需要的数据。\n\n你可以尝试增加 I/O 缓冲区大小，或者在 Logic Pro >“设置”>“音频”>“设备”中更改“多线程”选项。", "系统过载\n音频引擎未能及时处理所有需要的数据。\n\n你可以尝试增加 I/O 缓冲区大小，或者在 Logic Pro >“设置”>“音频”>“设备”中更改“多线程”选项，或者在不需要时将“ReWire 操作”设定为“关”。", "系統超載\n音訊引擎無法及時處理所有需要的資料。\n\n你可以嘗試增加 I/O 緩衝區大小，或在 Logic Pro >「設定」>「音訊」>「裝置」中更改「多執行緒」選項。", "系統超載\n音訊引擎無法及時處理所有需要的資料。\n\n你可以嘗試增加 I/O 緩衝區大小，或更改 Logic Pro >「設定」>「音訊」>「裝置」中的「多執行緒」選項，或在不需要時將「ReWire 動作」設定為「關閉」。"],
        rationale: "Logic's System Overload alert has no AXIdentifier; the heading of Apple's own rows is the locale-independent way to tell it from other blocking dialogs. Values of the three rows in all ten locales Logic 13.0 (7801) ships; Italian spells the heading two ways across them.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/System%20Overload%0AThe%20audio%20engine%20was%20unable%20to%20process%20all%20required%20data%20in%20time.#value",
        alsoDerivedFrom: ["logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/System%20Overload%0AThe%20audio%20engine%20was%20unable%20to%20process%20all%20required%20data%20in%20time.%0A%0AYou%20can%20try%20either%20increasing%20the%20I%2FO%20buffer%20size%20or%20changing%20the%20Multithreading%20option%20in%20Logic%20Pro%20%3E%20Settings%20%3E%20Audio%20%3E%20Devices.#value", "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/System%20Overload%0AThe%20audio%20engine%20was%20unable%20to%20process%20all%20required%20data%20in%20time.%0A%0AYou%20can%20try%20increasing%20the%20I%2FO%20buffer%20size%2C%20or%20changing%20the%20Multithreading%20option%20in%20Logic%20Pro%20%3E%20Settings%20%3E%20Audio%20%3E%20Devices%2C%20or%20set%20the%20ReWire%20Behavior%20to%20Off%20if%20not%20needed.#value"]
    )

    /// The tool's grid value -> the Region inspector's label for it.
    static let quantizeGridLabels: [String: LabelSet] = [
        "1/1": quantizeGridWholeNote,
        "1/2": quantizeGridHalfNote,
        "1/4": quantizeGridQuarterNote,
        "1/8": quantizeGridEighthNote,
        "1/16": quantizeGridSixteenthNote,
        "1/32": quantizeGridThirtySecondNote,
        "1/64": quantizeGridSixtyFourthNote,
        "1/4T": quantizeGridQuarterTriplet,
        "1/8T": quantizeGridEighthTriplet,
        "1/16T": quantizeGridSixteenthTriplet,
    ]
}

extension AXLocalePolicy {
    /// Only classify titles from the input popup. The checked root and
    /// submenu relationship are verified by the routing reader.
    enum InputMenu {
        static func isNoInput(_ title: String) -> Bool {
            noInputMenuLabel.matches(title, mode: .exact)
        }
    }

    static func matchesMenuBarItem(
        _ labels: LabelSet, role: String, title: @autoclosure () throws -> String
    ) rethrows -> Bool {
        guard role == kAXMenuBarItemRole as String else { return false }
        return try labels.matches(title(), mode: .exact)
    }

    static let inputPrefix = mixerTypeFilterInput.canonical + " "
    static let auxiliaryPrefix = mixerTypeFilterAux.canonical + " "
    static let deletePrefix = markerListDeleteMenuItem.canonical + " "
    static let tempoUnitSuffix = " bpm"
    static let legacyMuteTitle = "M"
    static let legacySoloTitle = "S"
    static let pluginNoteTitle = "Note"

    // Preserve exact menu spellings and singleton checks for routing writes.
    static func isOnlyPostFader(_ checks: [String]?) -> Bool {
        guard let checks else { return false }
        return checks.count == 1 && postFaderTitles.contains(checks[0])
    }

    // Exact spellings of the Send slot's menu, compared whole. Apple's rows in all ten languages:
    // with only English and Korean here, the other eight could not change a Send's mode or remove it.
    static let noSendMenuItem = LabelSet(
        canonical: "No Send",
        variants: ["센드 없음", "センド解除", "Kein Send", "Sin envío", "Pas d’envoi", "Nessuna mandata", "Sem Send", "没有发送", "無傳送"],
        rationale: "Item of an occupied Send slot's own menu, compared whole before a routing write or read. Ten locales from Apple's row of the same name.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/No%20Send#value"
    )
    static let postPanMenuItem = LabelSet(
        canonical: "Post Pan",
        variants: ["포스트 패닝", "ポストパン", "Post-Pan", "Post-panorámica", "Post-balance", "Post panning", "Pós-pan", "后声像", "後置聲像"],
        rationale: "Item of an occupied Send slot's own menu, compared whole before a routing write or read. Ten locales from Apple's row of the same name.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Post%20Pan#value"
    )
    static let preFaderMenuItem = LabelSet(
        canonical: "Pre Fader",
        variants: ["프리 페이더", "プリフェーダー", "Pre-Fader", "Pre-fader", "Pré-fader", "推子前", "前推子"],
        rationale: "Item of an occupied Send slot's own menu, compared whole before a routing write or read. Ten locales from Apple's row of the same name.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Pre%20Fader#value"
    )
    static let postFaderMenuItem = LabelSet(
        canonical: "Post Fader",
        variants: ["포스트 페이더", "ポストフェーダー", "Post-Fader", "Post-fader", "Pós-fader", "推子后", "後推子"],
        rationale: "Item of an occupied Send slot's own menu, compared whole before a routing write or read. Ten locales from Apple's row of the same name.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Post%20Fader#value"
    )
    static let independentPanMenuItem = LabelSet(
        canonical: "Independent Pan",
        variants: ["독립 패닝", "インディペンデントパン", "Unabhängiger Pan", "Panorámica independiente", "Panoramique indépendant", "Panning indipendente", "Pan Independente", "独立声像", "獨立聲像"],
        rationale: "Item of an occupied Send slot's own menu, compared whole before a routing write or read. Ten locales from Apple's row of the same name.",
        derivedFrom: "logic-canon://strings/Contents%2FFrameworks%2FLogic.framework%2FVersions%2FA%2FResources%2FLocalizable.strings/en/Independent%20Pan#value"
    )
    static let noSendTitles = Set(noSendMenuItem.labels)
    static let postPanTitles = Set(postPanMenuItem.labels)
    static let preFaderTitles = Set(preFaderMenuItem.labels)
    static let postFaderTitles = Set(postFaderMenuItem.labels)
    static let independentPanTitles = Set(independentPanMenuItem.labels)
    // Use the same ordered compositions the command-name policy verifies.
    // A language alone cannot choose between the two Chinese scripts.
    static let metronomeSearchNames: [String: String] = {
        let locales = ["en-US", "ko-KR", "ja-JP", "de-DE", "es-ES",
                       "fr-FR", "it-IT", "pt-BR", "zh-CN", "zh-TW"]
        let command = metronomeClickKeyCommandName
        let titles = [command.canonical] + command.variants
        guard titles.count == locales.count else { return [:] }
        var names = [String: String]()
        for (locale, title) in zip(locales, titles) {
            names[locale] = title
            if !locale.hasPrefix("zh-") {
                names[String(locale.prefix(2))] = title
            }
        }
        return names
    }()
}

/// Track-name keywords the session organize plan classifies by (#1688), per group name.
extension AXLocalePolicy {
    /// What Logic 13 (build 7801) puts on a copy: the whole values of Logic.framework's Localizable.strings
    /// for the keys `*copied` and `Copy of %@`, in en, de, es, fr, it, ja, ko, pt, zh_CN and zh_TW.
    static let copyMarks = ["*copied", "*kopiert", "*copiada", "*copié", "*copiato", "*コピー", "*복사됨", "*cópia", "*拷贝", "*已拷貝"]
    static let copyTemplates = ["Copy of %@", "Kopie von „%@“", "Copia de %@", "Copie de %@", "Copia di %@", "%@のコピー", "%@ 복사본",
                                "Cópia de %@", "“%@”的拷贝", "「%@」的拷貝"]

    static let organizeTokenKeywords: [(String, Set<String>)] = [
        ("vocals", ["vocal", "vocals", "vox", "voice", "bgv", "choir", "gesang", "stimme", "voz", "voix",
                   "chant", "voce", "coro", "chorus", "chœurs", "backings", "백보컬", "코러스", "和声", "和聲"]),
        ("drums", ["drum", "drums", "kick", "snare", "hihat", "hh", "tom", "toms", "overhead", "overheads",
                  "perc", "percussion", "cymbal", "ride", "clap", "schlagzeug", "bateria", "batería",
                  "batterie", "batteria", "caja", "grosse", "kicks", "snares", "hat", "hats", "hihats", "cymbals",
                  "crash", "claps", "rim", "rimshot", "shaker", "tambourine", "킥", "스네어", "キック", "鼓"]),
        ("orchestral", ["strings", "string", "violin", "violins", "viola", "cello", "contrabass", "brass",
                       "horn", "horns", "trumpet", "trombone", "flute", "oboe", "clarinet", "bassoon",
                       "streicher", "cuerdas", "cordes", "archi", "cordas", "violine", "violon",
                       "violino", "violín", "violoncelle"]),
        ("bass", ["bass", "sub", "808", "bajo", "basse", "basso", "baixo"]),
        ("guitars", ["guitar", "guitars", "gtr", "gitarre", "guitarra", "guitare", "chitarra"]),
        ("keys", ["piano", "keys", "rhodes", "organ", "epiano", "wurli", "klavier", "orgel", "órgano",
                 "organo", "orgue", "órgão", "teclado", "clavier", "pianoforte", "keyboard", "tastiera", "건반"]),
        ("synths", ["synth", "synths", "pad", "pads", "lead", "arp", "pluck", "sintetizador",
                   "synthé", "sintetizzatore", "패드", "리드", "パッド", "リード", "铺底", "鋪底"]),
        ("fx", ["fx", "sfx", "riser", "impact", "sweep", "noise", "efecto", "effet", "effetto",
               "efeito", "effekt", "effects", "효과", "特效"]),
    ]
    static let organizeSubstringKeywords: [(String, [String])] = [
        ("vocals", ["ボーカル", "보컬", "人声", "人聲", "コーラス", "伴唱", "和声部", "和聲部"]),
        ("drums", ["ドラム", "드럼", "킥드럼", "스네어드럼", "하이햇",
                   "スネア", "ハイハット", "キックドラム", "底鼓", "大鼓", "小鼓", "军鼓", "軍鼓", "踩镲", "踩鈸", "架子鼓", "爵士鼓"]),
        ("orchestral", ["스트링", "弦乐", "弦樂", "バイオリン", "바이올린", "小提琴",
                         "첼로", "브라스", "チェロ", "ブラス", "大提琴", "铜管", "銅管"]),
        ("bass", ["ベース", "베이스", "贝斯", "貝斯", "低音"]),
        ("guitars", ["ギター", "일렉기타", "통기타", "어쿠스틱 기타", "일렉 기타", "吉他"]),
        ("keys", ["ピアノ", "피아노", "钢琴", "鋼琴", "オルガン", "오르간", "风琴", "風琴", "키보드", "キーボード", "键盘", "鍵盤"]),
        ("synths", ["シンセ", "신스", "合成器", "신스패드", "シンセパッド", "合成垫", "合成墊", "主奏", "音垫", "音墊"]),
        ("fx", ["効果音", "音效", "효과음", "이펙트", "エフェクト", "效果音"]),
    ]
}
