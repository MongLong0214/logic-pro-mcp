import ApplicationServices
import Foundation
import Testing
@testable import LogicProMCP

/// #60 (Phase 4): the remaining read-only classifier token bags — mixer /
/// inspector / channel-strip / plugin-slot (surface #3) and region /
/// track-content / track-type (surface #5) — are centralized into
/// `AXLocalePolicy` instead of inline literals. These tests (1) pin each new
/// LabelSet to the EXACT token set the inline code carried (the behavior-
/// preservation guard — any dropped/changed token fails here), (2) check the
/// EN+KO match semantics, and (3) drive the accessible classifiers end-to-end
/// in both locales. None of these gate a State-A success.
@Suite("Issue60 locale phase 4 classifier bags")
struct Issue60LocalePhase4Tests {
    @Test("the own zoom sliders cannot become pan by two-slider elimination",
          arguments: ["水平缩放", "垂直缩放", "Horizontal Zoom", "Vertical Zoom"])
    func ownZoomCannotBecomeAnInferredPan(description: String) throws {
        let b = FakeAXRuntimeBuilder(), strip = b.element(904980)
        let volume = b.element(904981), other = b.element(904982)
        b.setRole(strip, kAXGroupRole as String)
        for slider in [volume, other] {
            b.setRole(slider, kAXSliderRole as String)
            b.setChildren(slider, [])
        }
        b.setAttribute(volume, kAXDescriptionAttribute as String, "Volume")
        b.setAttribute(other, kAXDescriptionAttribute as String, description)
        b.setChildren(strip, [volume, other])
        // Independent own Horizontal/Vertical Zoom row values. This is a negative
        // selector boundary, not proof that a native Mixer strip contains these controls.
        #expect(AXLogicProElements.findPanControl(in: strip, runtime: b.makeAXRuntime(), requireUnique: true) == nil)
        b.setAttribute(other, kAXDescriptionAttribute as String, "Pan")
        let pan = try #require(AXLogicProElements.findPanControl(in: strip, runtime: b.makeAXRuntime(), requireUnique: true))
        #expect(CFEqual(pan, other))
    }

    @Test("localized Aux and Drummer tokens reach the actual header reader",
          arguments: ["辅助", "鼓手"])
    func localizedHeaderTypeTokensReachActualReader(description: String) {
        let b = FakeAXRuntimeBuilder(), header = b.element(904995)
        b.setAttribute(header, kAXRoleAttribute as String, kAXGroupRole as String)
        b.setAttribute(header, kAXDescriptionAttribute as String, description)
        b.setChildren(header, [])
        let track = AXValueExtractors.extractTrackState(from: header, index: 0, runtime: b.makeAXRuntime())
        #expect(track.type == (description == "辅助" ? .aux : .drummer))
    }

    // MARK: - Token-coverage guard (each bag == its original inline token list)

    @Test("every Phase 4 LabelSet carries exactly its original inline tokens")
    func bagsPreserveOriginalTokens() {
        let cases: [(String, [String], Set<String>)] = [
            // Extended 2026-09-16 (#892). Every string past the original two is a value Apple
            // ships at the row this LabelSet names in `derivedFrom` -- `Inspector#acc` -- not a
            // translation anybody wrote. The set stays EXACT here on purpose: that is what makes
            // this a drift guard, so a future addition still has to say where it came from.
            ("mixerInspectorContext", AXLocalePolicy.mixerInspectorContext.labels, ["inspector", "인스펙터", "インスペクタ", "Informationen", "Inspecteur", "Inspetor", "检查器", "檢閱器"]),
            // Extended 2026-09-16 (#892). Every string past the original two is a value Apple
            // ships at the row this LabelSet names in `derivedFrom` -- `Mixer#acc` -- not a
            // translation anybody wrote. The set stays EXACT here on purpose: that is what makes
            // this a drift guard, so a future addition still has to say where it came from.
            ("mixerNamedElement", AXLocalePolicy.mixerNamedElement.labels, ["mixer", "믹서", "ミキサー", "Mezclador", "Table de mixage", "混音器"]),
            // Own send-knob QuickHelp Title values; legacy fragments remain. The French
            // source value has a trailing NBSP, trimmed by the existing .labels getter.
            ("sliderSendHint", AXLocalePolicy.sliderSendHint.labels,
             ["send", "센드", "Send Level knob", "센드 레벨 노브", "センドレベルノブ", "Send-Drehregler",
              "Botón “Nivel de envío”", "Potentiomètre Niveau d’envoi", "“发送电平”旋钮"]),
            ("sliderZoomHint", AXLocalePolicy.sliderZoomHint.labels,
             ["zoom", "확대", "Horizontal Zoom", "Vertical Zoom", "Horizontal-Zoom", "Vertikal-Zoom",
              "Zoom horizontal", "Zoom vertical", "Zoom orizzontale", "Zoom verticale", "横方向にズーム", "縦方向にズーム",
              "수평 확대/축소", "수직 확대/축소", "水平缩放", "垂直缩放", "水平縮放", "垂直縮放"]),
            // Extended 2026-09-26 (#904) from the row in `derivedFrom` -- `Volume#acc`. Ten locales
            // add two strings: `Volume` is what seven of them ship and `볼륨`/`ボリューム` were already
            // here, so only Spanish `Volumen` and the Chinese `音量` are new. `fader` stays as the
            // tolerance it was. The set stays EXACT here on purpose: that is what makes this a drift
            // guard, so a future addition still has to say where it came from.
            // #1697: Logic 13 slider descriptions identify the control without Quick Help.
            ("sliderVolumeHint", AXLocalePolicy.sliderVolumeHint.labels,
             ["volume", "fader", "볼륨", "ボリューム", "Volumen", "音量", "volume fader", "fader de volume",
              "音量推子", "볼륨 페이더", "ボリュームフェーダー", "fader de volumen", "Lautstärkeregler",
              "curseur de volume", "cursore volume"]),
            // Extended 2026-09-26 (#904) from the row in `derivedFrom` -- `Pan#par`. Apple ships `Pan`
            // in seven locales and Italian `Panning`, both already members up to case, so only the
            // two Chinese values are new; `패닝` and `밸런스` stay as the readings they were. `聲像` is
            // Logic 13.0 (7801)'s zh_TW; `相位` is Logic 12.3 (6674)'s and stays for 12.x.
            // #1697: German and Spanish pan descriptions also work with scalar Help omitted.
            ("sliderPanHint", AXLocalePolicy.sliderPanHint.labels,
             ["pan", "panning", "패닝", "밸런스", "パン", "声像", "相位", "聲像", "Balance", "panorámica"]),
            // Extended 2026-09-25 (#977) from the two rows these LabelSets now name in `derivedFrom`:
            // MAGUI `bypass` at the insert slot, MAToolKit `bypass` in the editor window. They differ
            // only in German -- `Umgehen` at the slot and `Bypass` in the editor, both read off a
            // running de-DE Logic -- which is why one set could not be both.
            ("pluginBypassControl", AXLocalePolicy.pluginBypassControl.labels, ["bypass", "바이패스", "バイパス", "Umgehen", "desactivar", "inactif", "ignora", "旁通", "略過"]),
            ("pluginEditorBypassControl", AXLocalePolicy.pluginEditorBypassControl.labels, ["bypass", "바이패스", "バイパス", "desactivar", "inactif", "ignora", "旁通", "略過"]),
            // Extended 2026-09-18 (#892) from the row this LabelSet now names in `derivedFrom`.
            // Apple's `Read` is `Read` in nine locales and `읽기` in exactly one, so the English
            // word this set already carried left KOREAN uncovered -- the single case that neither
            // this filter nor `pluginAutomationLabelSubstring` caught, because the substring rule
            // needs `오토메이션` and a bare mode label has none. The Korean SENTENCE stays: it is
            // what a running Logic 12.3 ko-KR renders on all 22 automation groups, read
            // 2026-09-18, and it is the value of no row -- Apple ships `Read` and
            // `automation enabled` separately and ships nothing that joins them.
            ("pluginAutomationLabelExact", AXLocalePolicy.pluginAutomationLabelExact.labels, ["Read", "읽기", "읽기, 오토메이션이 활성화됨"]),
            // Extended 2026-09-16 (#892). Every string past the original two is a value Apple
            // ships at the row this LabelSet names in `derivedFrom` -- MAMixer's `Localizable.strings` key `automation` -- not a
            // translation anybody wrote. The set stays EXACT here on purpose: that is what makes
            // this a drift guard, so a future addition still has to say where it came from.
            // `Automation` was added 2026-11-20 from the de-DE census on Logic 13.0 (7801): record
            // `2026-11-20-de-DE-mixer-channel_strips-census`, read off an AXCheckBox description.
            // Matching is case-insensitive, so it changes no match; it is the measured German cell.
            ("pluginAutomationLabelSubstring", AXLocalePolicy.pluginAutomationLabelSubstring.labels, ["automation", "오토메이션", "オートメーション", "automatización", "automazione", "automação", "自动化", "自動混音", "Automation"]),
            ("audioPluginSlotLabel", AXLocalePolicy.audioPluginSlotLabel.labels,
             ["audio plug-in", "audio effect", "오디오 플러그인", "오디오 이펙트", "オーディオプラグイン", "Audio-Plug-in",
              "módulo de audio", "plugin audio", "音频插件", "音訊外掛模組", "module audio", "plug-in de áudio",
              "Audio Effect slot", "Audioeffekt-Slot", "Ranura de efectos de audio", "Slot d’effet audio",
              "オーディオエフェクトスロット", "오디오 이펙트 슬롯", "音频效果插槽"]),
            ("sendOrIOControlLabel", AXLocalePolicy.sendOrIOControlLabel.labels,
             ["send", "센드", "input", "output", "입력", "출력", "Send slot", "센드 슬롯", "センドスロット", "Send-Slot",
              "Ranura de envío", "Slot d’envoi", "发送插槽", "Input slot", "입력 슬롯", "入力スロット", "Input-Slot",
              "Ranura de entrada", "Slot d’entrée", "输入插槽", "Output slot", "출력 슬롯", "出力スロット", "Output-Slot",
              "Ranura de salida", "Slot de sortie", "输出插槽"]),
            ("nonInsertButtonText", AXLocalePolicy.nonInsertButtonText.labels, [
                "send", "센드", "input", "입력", "output", "출력", "group", "그룹",
                "channel mode", "채널 모드", "eq", "setting", "설정",
                "gain reduction", "게인 축소", "mute", "음소거", "solo", "record", "녹음",
                "monitor", "모니터링", "volume", "볼륨", "fader", "페이더",
                "pan", "패닝", "밸런스",
            ]),
            // Extended 2026-09-26 (#904) from the row in `derivedFrom` -- `Pan#par`, the same row as
            // sliderPanHint. This set never carried `panning`, so Italian `Panning` is new here where
            // it was a duplicate up to case there; `팬` and `밸런스` stay as the readings they were.
            ("headerPanHint", AXLocalePolicy.headerPanHint.labels, ["pan", "팬", "밸런스", "パン", "Panning", "声像", "相位", "聲像"]),
            // `Spuren Titel` added 2026-09-12 (#876), read off the de-DE navigation-free census as the
            // AXDescription of the AXGroup this label addresses. Not drift: without it `located_band`
            // and every reader keyed on this description find nothing on a German Logic, which is the
            // same shape as the `リージョン` note below — an empty answer where something is on screen.
            // `トラックヘッダ` added 2026-09-18, and it was not a new measurement: it had been in
            // `Scripts/livekit/evidence.py` all along while the policy lacked it, which
            // `check-livekit-locale-aliases.py` reported as a WARNING that exits 0. A spelling
            // somebody read that the product cannot match is a language the product does not work
            // in, so that guard fails on it now -- and this was the last entry standing between it
            // and being able to.
            // Extended 2026-09-28 (#904) by composition, not from a row: Apple's `%@ header`
            // template with the `Tracks` noun, whose Korean, Japanese and German products are the
            // three members already here. LABELSETS-WITHOUT-A-ROW.json records both factors and
            // check-new-labelsets-name-a-row.py multiplies them against this set.
            ("trackHeadersDescription", AXLocalePolicy.trackHeadersDescription.labels,
             ["track headers", "track header", "tracks header", "tracks headers", "트랙 헤더",
              "Spuren Titel", "トラックヘッダ", "Cabecera de Pistas", "En-tête Pistes", "Intestazione di Tracce", "Cabeçalho de Pistas", "轨道 标头", "音軌 標題"]),
            ("projectPickerWindow", AXLocalePolicy.projectPickerWindow.labels,
             ["프로젝트 선택", "choose a project", "choose project", "new from template",
              "プロジェクトを選択", "Wähle ein Projekt aus", "Seleccionar un proyecto", "Choisir un projet",
              "Scegli un progetto", "Escolha um projeto", "选取项目", "選擇計畫案"]),
            // The compound container predicate now reuses the extractor's two field authorities.
            ("tempoFieldLabel", AXLocalePolicy.tempoFieldLabel.labels,
             ["tempo", "bpm", "템포", "テンポ", "Ritmo", "Andamento", "速度", "拍速"]),
            ("playheadPositionFieldLabel", AXLocalePolicy.playheadPositionFieldLabel.labels,
             ["position", "playhead position", "재생헤드 위치", "再生ヘッドの位置", "Position der Abspielposition",
              "Posición del cursor de reproducción", "Position de la tête de lecture", "Posizione testina di riproduzione",
              "Posição do Cursor de Reprodução", "播放头位置", "播放磁頭位置"]),
            // `Spuren enthält` added 2026-09-12 (#876), same census, same reason as the row above.
            // Extended 2026-09-28 (#904) by composition, not from a row: Apple's `%@ contents`
            // template with the `Tracks` noun, whose Korean, Japanese and German products are the
            // three members already here. LABELSETS-WITHOUT-A-ROW.json records both factors and
            // check-new-labelsets-name-a-row.py multiplies them against this set.
            ("trackContentExplicit", AXLocalePolicy.trackContentExplicit.labels, ["트랙 콘텐츠", "track content", "track contents", "tracks content", "tracks contents", "トラックコンテンツ", "Spuren enthält", "Contenido de Pistas", "Pistes contenus", "Contenuto di Tracce", "Conteúdos de Pistas", "“轨道”内容", "音軌 內容"]),
            ("trackContentGeneric", AXLocalePolicy.trackContentGeneric.labels, ["콘텐츠", "content", "contents"]),
            ("regionKindDrummer", AXLocalePolicy.regionKindDrummer.labels,
             ["drummer", "session player", "드러머", "세션 플레이어", "Session Player", "鼓手", "伴奏乐手"]),
            ("regionKindMidi", AXLocalePolicy.regionKindMidi.labels, ["midi"]),
            // Extended 2026-09-16 (#892) from the row this LabelSet names in `derivedFrom`.
            // German, Spanish, French and Italian keep the English word, so ten locales yield six
            // distinct strings -- the set is what the product can match, not one entry per language.
            ("regionKindAudio", AXLocalePolicy.regionKindAudio.labels, ["audio", "오디오", "オーディオ", "Áudio", "音频", "音訊"]),
            // `リージョン` added 2026-09-06, measured from the ja-JP arrange-regions census. Not
            // drift: without it `AccessibilityChannel+Regions.swift:244` classified every Japanese
            // region as NOT a region, so `get_regions` returned an empty enumeration with no error
            // while a region was on screen — `nonRegion: 1, returned_count: 0` on four live heads
            // against `nonRegion: 0` for the same project in English.
            // Extended to ten locales on 2026-09-18 from Apple's `Region` row. Not drift, and the
            // same failure as the Japanese line above one scale up: matching is
            // diacritic-sensitive, so `region` covered German and Italian by accident while
            // Spanish `Pasaje`, French `Région`, Portuguese `Região` and both Chinese matched
            // nothing -- `get_regions` answered `returned_count: 0, complete: true` in five
            // languages, an empty project stated confidently.
            ("regionHelpKeyword", AXLocalePolicy.regionHelpKeyword.labels,
             ["region", "리전", "リージョン", "Région", "Pasaje", "Regione", "Região", "片段", "區段"]),
            // Japanese added 2026-09-07 (#778). Every one was READ, not translated: the ja-JP and
            // en-US navigation-free censuses of 2026-09-05 walk the same surfaces in the same
            // order, 1005 of 1031 rows align as matching blocks, and the aligned ja-JP row is the
            // label. Each is backed by the element it was read on — `パン` and `ボリューム` off
            // AXSlider descriptions, `バイパス` off an insert slot's checkbox, `オフ` off the
            // inspector's automation popup — and the live harness passed on a Japanese Logic at
            // the head that added them.
        ]
        for (name, labels, expected) in cases {
            #expect(Set(labels) == expected, "\(name) token drift: \(Set(labels).symmetricDifference(expected))")
        }
    }

    @Test("every Phase 4 classifier bag carries at least one Korean variant")
    func everyBagHasKorean() {
        let bags: [(String, AXLocalePolicy.LabelSet)] = [
            ("mixerInspectorContext", AXLocalePolicy.mixerInspectorContext),
            ("mixerNamedElement", AXLocalePolicy.mixerNamedElement),
            ("sliderSendHint", AXLocalePolicy.sliderSendHint),
            ("sliderZoomHint", AXLocalePolicy.sliderZoomHint),
            ("sliderVolumeHint", AXLocalePolicy.sliderVolumeHint),
            ("sliderPanHint", AXLocalePolicy.sliderPanHint),
            ("pluginBypassControl", AXLocalePolicy.pluginBypassControl),
            ("pluginEditorBypassControl", AXLocalePolicy.pluginEditorBypassControl),
            ("audioPluginSlotLabel", AXLocalePolicy.audioPluginSlotLabel),
            ("sendOrIOControlLabel", AXLocalePolicy.sendOrIOControlLabel),
            ("headerPanHint", AXLocalePolicy.headerPanHint),
            ("trackHeadersDescription", AXLocalePolicy.trackHeadersDescription),
            ("projectPickerWindow", AXLocalePolicy.projectPickerWindow),
            ("tempoFieldLabel", AXLocalePolicy.tempoFieldLabel),
            ("playheadPositionFieldLabel", AXLocalePolicy.playheadPositionFieldLabel),
            ("trackContentExplicit", AXLocalePolicy.trackContentExplicit),
            ("trackContentGeneric", AXLocalePolicy.trackContentGeneric),
            ("regionKindDrummer", AXLocalePolicy.regionKindDrummer),
            ("regionKindAudio", AXLocalePolicy.regionKindAudio),
            ("regionHelpKeyword", AXLocalePolicy.regionHelpKeyword),
        ]
        for (name, bag) in bags {
            let hasKorean = bag.labels.contains { $0.unicodeScalars.contains { (0xAC00...0xD7A3).contains($0.value) } }
            #expect(hasKorean, "\(name) must carry a Korean variant")
        }
    }

    // MARK: - Match semantics (EN + KO), mirroring the call-site usage

    @Test("containsAny matches EN + KO and rejects unrelated text (classifier semantics)")
    func containsAnySemantics() {
        #expect(AXLocalePolicy.mixerInspectorContext.containsAny(in: "track inspector area"))
        #expect(AXLocalePolicy.mixerInspectorContext.containsAny(in: "그룹 인스펙터"))
        #expect(!AXLocalePolicy.mixerInspectorContext.containsAny(in: "mixer area"))

        #expect(AXLocalePolicy.regionKindDrummer.containsAny(in: "drummer track 1"))
        #expect(AXLocalePolicy.regionKindDrummer.containsAny(in: "세션 플레이어 리전"))
        #expect(!AXLocalePolicy.regionKindDrummer.containsAny(in: "audio region"))

        #expect(AXLocalePolicy.regionHelpKeyword.containsAny(in: "Audio Region starts at bar 5"))
        #expect(AXLocalePolicy.regionHelpKeyword.containsAny(in: "리전은 5마디에서 시작"))
        // Verbatim from the ja-JP arrange-regions census of 2026-09-05 — the string Logic actually
        // puts on a region's AXHelp, not a translation of the English one.
        #expect(AXLocalePolicy.regionHelpKeyword.containsAny(
            in: "リージョンの開始位置は1 bar 、終了位置は2 小節 です, MIDIリージョン. "
                + "MIDIノートおよびコントローライベントが含まれています。"))
        #expect(!AXLocalePolicy.regionHelpKeyword.containsAny(in: "marker at bar 5"))

        #expect(AXLocalePolicy.pluginBypassControl.containsAny(in: "bypass"))
        #expect(AXLocalePolicy.pluginBypassControl.containsAny(in: "바이패스 버튼"))
        #expect(!AXLocalePolicy.pluginBypassControl.containsAny(in: "open plugin window"))
    }

    @Test("containsAny is diacritic-SENSITIVE, mirroring the inline String.contains it replaced")
    func containsAnyIsDiacriticSensitive() {
        // Plain forms match (the actual EN/KO strings Logic emits).
        #expect(AXLocalePolicy.mixerInspectorContext.containsAny(in: "inspector"))
        #expect(AXLocalePolicy.sliderSendHint.containsAny(in: "send level"))
        #expect(AXLocalePolicy.tempoFieldLabel.containsAny(in: "tempo"))
        // Accented-Latin forms must NOT match — folding them would widen matching
        // beyond the original `text.contains(token)` and misclassify in accented
        // locales (French/Spanish/Portuguese Logic UIs).
        #expect(!AXLocalePolicy.mixerInspectorContext.containsAny(in: "ínspector"))
        #expect(!AXLocalePolicy.sliderSendHint.containsAny(in: "sénd"))
        #expect(!AXLocalePolicy.tempoFieldLabel.containsAny(in: "témpo"))
        #expect(!AXLocalePolicy.pluginBypassControl.containsAny(in: "bypáss"))
        // Case-insensitivity is retained (needed for the raw-help region site).
        #expect(AXLocalePolicy.regionHelpKeyword.containsAny(in: "Audio Region at bar 5"))
        // Korean canonical matching is preserved.
        #expect(AXLocalePolicy.regionKindDrummer.containsAny(in: "세션 플레이어 리전"))
    }

    @Test("mixerNamedElement exact-equality semantics (normalized on both sides)")
    func mixerNamedElementExact() {
        // Mirrors the call site, which asks `containsNormalized` (#977): the member keeps Apple's
        // capitals, so a lowercased candidate tested against `.labels` never found `Table de mixage`.
        #expect(AXLocalePolicy.mixerNamedElement.containsNormalized(" Mixer "))
        #expect(AXLocalePolicy.mixerNamedElement.containsNormalized("믹서"))
        #expect(AXLocalePolicy.mixerNamedElement.containsNormalized("table  de mixage"))
        #expect(!AXLocalePolicy.mixerNamedElement.containsNormalized("mixer area"))
    }

    @Test("trackContent normalized-exact bags: explicit vs generic do not overlap")
    func trackContentExactness() {
        #expect(AXLocalePolicy.trackContentExplicit.labels.contains("트랙 콘텐츠"))
        #expect(AXLocalePolicy.trackContentExplicit.labels.contains("track content"))
        #expect(AXLocalePolicy.trackContentGeneric.labels.contains("콘텐츠"))
        #expect(AXLocalePolicy.trackContentGeneric.labels.contains("content"))
        #expect(Set(AXLocalePolicy.trackContentExplicit.labels).isDisjoint(with: Set(AXLocalePolicy.trackContentGeneric.labels)))
    }

    /// The strings Logic actually shows, put through the SAME predicate the
    /// classifier calls. Asserting membership of the stored form only would pass
    /// while the product still failed: the stored English form is lowercase and
    /// Logic shows `Tracks contents`.
    ///
    /// This test used to restate the normalization inline, which made it a
    /// second authority — and it hid a real defect for a day. `Spuren enthält`
    /// was in the policy with the capital Logic renders, the classifier
    /// lowercased the observed description and then compared case-SENSITIVELY,
    /// and German region readback failed live with `Track Content group not
    /// found` while the landmark list in that error printed the group. A test
    /// carrying its own copy of the normalizer would have matched the copy, not
    /// the product. The strings are verbatim from
    /// `docs/observations/2026-09-05-{en-US,ja-JP}-arrange-regions-census.json`
    /// and the de-DE census of 2026-09-12.
    @Test("the canvas description Logic shows classifies as explicit track content",
          arguments: ["Tracks contents", "トラックコンテンツ", "Spuren enthält"])
    func shownCanvasDescriptionIsExplicit(shown: String) {
        #expect(AXLocalePolicy.trackContentExplicit.containsNormalized(shown))
    }

    /// The track-header rail carries the same shape of defect, and the same
    /// German spelling risk. `Spuren Titel` is read off the de-DE census.
    @Test("the track-header description Logic shows classifies as the header rail",
          arguments: ["Track Headers", "Tracks header", "트랙 헤더", "Spuren Titel"])
    func shownTrackHeaderDescriptionIsTheRail(shown: String) {
        #expect(AXLocalePolicy.trackHeadersDescription.containsNormalized(shown))
    }

    /// The normalized matcher must still be exact about CONTENT. A case-blind
    /// comparison that also went substring-blind would classify the whole
    /// arrange window as the canvas.
    @Test("normalized membership stays exact about content, not just case",
          arguments: ["tracks contents area", "content", "", "   "])
    func normalizedMembershipIsStillExact(shown: String) {
        #expect(!AXLocalePolicy.trackContentExplicit.containsNormalized(shown))
    }

    /// The generic fallback carries no Japanese form on purpose. The ja-JP
    /// census shows no AXGroup whose description is `コンテンツ`; the eight rows
    /// carrying that substring are menu titles, help sentences, and the
    /// explicit group itself. A form written here would be a translation of a
    /// string Logic does not show, which is what the ledger refuses.
    @Test("the generic content fallback has no Japanese form, because none was measured")
    func genericFallbackHasNoJapaneseForm() {
        #expect(!AXLocalePolicy.trackContentGeneric.labels.contains("コンテンツ"))
        #expect(!AXLocalePolicy.trackContentGeneric.labels.contains("トラックコンテンツ"))
    }

    // MARK: - Functional (drive the accessible classifiers, EN + KO)

    @Test("isProjectPickerWindow classifies the picker by title (EN + KO), not a real project",
          arguments: [
            ("Choose a Project", true),
            ("프로젝트 선택", true),
            ("New from Template", true),
            ("My Song - Tracks", false),
            ("Untitled 6 - Tracks", false),
          ])
    func projectPickerClassifier(title: String, expected: Bool) {
        let b = FakeAXRuntimeBuilder()
        let app = b.element(9100)
        let window = b.element(9101)
        b.setAttribute(app, kAXMainWindowAttribute as String, window)
        b.setAttribute(window, kAXRoleAttribute as String, kAXWindowRole as String)
        b.setAttribute(window, kAXTitleAttribute as String, title)
        let isPicker = AXLogicProElements.isProjectPickerWindow(window, runtime: b.makeLogicRuntime(appElement: app))
        #expect(expected ? isPicker : !isPicker, "title=\(title)")
    }

    @Test("findPanControlInHeader locates the pan slider by Korean child description")
    func panLocatorKorean() {
        let b = FakeAXRuntimeBuilder()
        let header = b.element(9200)
        let pan = b.element(9201)
        b.setAttribute(pan, kAXRoleAttribute as String, kAXSliderRole as String)
        b.setAttribute(pan, kAXDescriptionAttribute as String, "")
        let panIndicator = b.element(9202)
        b.setAttribute(panIndicator, kAXRoleAttribute as String, "AXValueIndicator")
        b.setAttribute(panIndicator, kAXDescriptionAttribute as String, "0 팬")
        b.setChildren(pan, [panIndicator])
        let vol = b.element(9203)
        b.setAttribute(vol, kAXRoleAttribute as String, kAXSliderRole as String)
        b.setAttribute(vol, kAXDescriptionAttribute as String, "볼륨")
        b.setChildren(header, [pan, vol])
        let found = AXLogicProElements.findPanControlInHeader(header, runtime: b.makeAXRuntime())
        #expect(found != nil && CFEqual(found!, pan))
    }

    // The old list-only positives also described an assigned send, observed
    // on Logic 12.3 en-US in #291. Keep those cases as explicit negative controls.
    @Test("occupied inserts require bypass+open, not bypass+list (EN + KO)",
          arguments: [("Bypass", "Open", true), ("바이패스", "열기", true),
                      ("Bypass", "List", false), ("바이패스", "목록", false)])
    func occupiedPluginSlotByLabel(bypassLabel: String, openLabel: String, expected: Bool) {
        let b = FakeAXRuntimeBuilder()
        let slot = b.element(9300)
        b.setAttribute(slot, kAXRoleAttribute as String, kAXGroupRole as String)
        let bypass = b.element(9301)
        b.setAttribute(bypass, kAXRoleAttribute as String, kAXCheckBoxRole as String)
        b.setAttribute(bypass, kAXDescriptionAttribute as String, bypassLabel)
        let open = b.element(9302)
        b.setAttribute(open, kAXRoleAttribute as String, kAXButtonRole as String)
        b.setAttribute(open, kAXDescriptionAttribute as String, openLabel)
        b.setChildren(slot, [bypass, open])
        let observed = AXLogicProElements.isOccupiedPluginSlotElement(slot, runtime: b.makeAXRuntime())
        if expected {
            #expect(observed)
        } else {
            #expect(!observed)
        }
    }

    @Test("pluginSlotDisplayName rejects automation-mode labels (EN + KO), accepts a real name",
          arguments: [
            ("읽기, 오토메이션이 활성화됨", nil as String?),
            ("Read", nil as String?),
            ("Volume Automation", nil as String?),
            ("채널 EQ 오토메이션", nil as String?),
            ("Channel EQ", "Channel EQ"),
            ("컴프레서", "컴프레서"),
          ])
    func pluginDisplayNameRejectsAutomation(description: String, expected: String?) {
        let b = FakeAXRuntimeBuilder()
        let slot = b.element(9400)
        b.setAttribute(slot, kAXRoleAttribute as String, kAXGroupRole as String)
        b.setAttribute(slot, kAXDescriptionAttribute as String, description)
        let name = AXLogicProElements.pluginSlotDisplayName(slot, runtime: b.makeAXRuntime())
        #expect(name == expected, "desc=\(description)")
    }
}
