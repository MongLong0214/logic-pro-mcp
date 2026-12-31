import AVFoundation
import AppKit
import ApplicationServices

/// Passive, whole-bar Desktop observation. Never enable Flex or change selection.
enum FlexPitchLive {
    private static let session = UUID().uuidString

    static func generation(_ project: URL, data: LogicProjectData, region: LogicProjectData.RegionEntry) throws -> String {
        let file = try OfflineProjectEditor.projectDataURL(project)
        let slot = LogicProjectData.u32(data.bytes, region.entryHead + LogicProjectData.Audio.entryOrdinalAt)
        let files = data.records.filter {
            $0.tag == LogicProjectData.Audio.fileTag &&
                LogicProjectData.u16(data.bytes, $0.start + LogicProjectData.Markers.slotAt) == slot
        }
        guard files.count == 1, let audio = files.first,
              audio.payloadSize >= LogicProjectData.Audio.nameAt, data.fileMagic(audio) <= audio.end else {
            throw LogicProjectData.Failure.outOfRange("missing or ambiguous Flex media record")
        }
        let source = try data.flexAudioFile(entryHead: region.entryHead, project: project.path)
        let media = project.appendingPathComponent("Media/Audio Files")
        guard source.url.resolvingSymlinksInPath().deletingLastPathComponent().path == media.standardizedFileURL.path,
              let record = data.audioRegionRecord(entryHead: region.entryHead),
              record.payloadSize >= LogicProjectData.Audio.regionFramesAt + 4,
              let sound = try? AVAudioFile(forReading: source.url),
              sound.length >= source.offset + LogicProjectData.u32(data.bytes, record.payload + LogicProjectData.Audio.regionFramesAt)
        else { throw LogicProjectData.Failure.outOfRange("missing or incomplete packaged Flex audio") }
        var identity = session + project.path + data.savedFlexRegion(region).rawValue
        for url in [file, source.url] {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                throw LogicProjectData.Failure.outOfRange("unreadable Flex generation")
            }
            identity += "/\(info.st_dev)/\(info.st_ino)/\(info.st_size)/\(info.st_ctimespec.tv_sec)/\(info.st_ctimespec.tv_nsec)"
        }
        return identity
    }

    static func token(_ generation: String, _ saved: String) -> String {
        "fp_" + OfflineOrganize.sha256(Array((generation + saved).utf8))
    }

    /// Name inside the quotes of a track label such as `Track 4 “Audio 3”`, `Spur 4 „Audio 3“` or `Piste 4 « Audio 3 »`.
    static func trackName(_ label: String) -> String? {
        #if DEBUG
        LanguageTrace.parses("flexPitchTrackName", label)
        #endif
        let open = Set<Character>("“\"「‘„«"), close = Set<Character>("”\"」’“»")
        guard let a = label.firstIndex(where: { open.contains($0) }),
              let b = label.lastIndex(where: { close.contains($0) }), a < b else { return nil }
        var name = label[label.index(after: a)..<b]
        if label[a] == "«" {   // French sets a no-break space inside each mark.
            if let space = name.first, space.isWhitespace { name.removeFirst() }
            if let space = name.last, space.isWhitespace { name.removeLast() }
        }
        return name.isEmpty ? nil : String(name)
    }

    /// Logic 13.0.1 labels the lane of the edited region "Track 1 “Audio 1”" in the
    /// editor window whatever the track's row in the Tracks window, so the lane label
    /// binds nothing there. The editor's track legend shows the track's own name; it
    /// must equal the selected header's name, which no other header may carry.
    static func editorBinds(header label: String, others: [String], legends: [String]) -> Bool {
        #if DEBUG
        LanguageTrace.compared("track header with the legend of the editor")
        #endif
        guard let name = trackName(label), others.compactMap(trackName).filter({ $0 == name }).count == 1 else { return false }
        return legends.filter { $0 == name }.count == 1
    }

    /// The help of the region names whole bars and, where Logic publishes Quick Help, the kind of region.
    static func showsRegion(_ help: String, start: Int, finish: Int) -> Bool {
        AccessibilityChannel.parseRegionBars(from: help) == (start, finish)
            && ["audio", "unknown"].contains(AccessibilityChannel.classifyRegionKind(name: "", help: help))
    }

    static func headerIndex(_ objects: [Int], object: Int, row: Int, headerCount: Int) -> Int? {
        // The closing Output row in the saved arrange run has no Tracks header.
        let tracks = objects.dropLast()
        guard tracks.count == headerCount, row > 0, row <= headerCount,
              tracks[row - 1] == object, objects.filter({ $0 == object }).count == 1 else { return nil }
        return row - 1
    }

    struct Unread: Error { let step: String }

    /// Reads the open editor; nothing is pressed, so Logic may stand behind another app. The failure names
    /// the first thing that did not bind the editor to the saved region.
    static func observe(_ project: URL, data: LogicProjectData, region: LogicProjectData.RegionEntry) -> Result<String, Unread> {
        var step = "logic_or_saved_region"
        let generation = observe(project, data: data, region: region, step: &step)
        return generation.map(Result.success) ?? .failure(Unread(step: step))
    }

    private static func observe(_ project: URL, data: LogicProjectData, region: LogicProjectData.RegionEntry,
                                step: inout String) -> String? {
        let signatures = data.timeSignatures()
        guard let logic = ProcessUtils.logicProPID(), signatures.count == 1, let bar = signatures.first?.barTicks, bar > 0,
              region.start >= 38400, (region.start - 38400) % bar == 0,
              let run = try? data.arrangeRun(), !region.name.isEmpty,
              let generation = try? Self.generation(project, data: data, region: region) else { return nil }
        let objects = data.arrangeRows(run).map(\.objectID)
        let row = LogicProjectData.u16(data.bytes, region.entryHead + LogicProjectData.SongEntries.rowAt)
        let start = 1 + (region.start - 38400) / bar
        var end = region.entryHead + 80
        while end + 80 <= data.bytes.count, data.bytes[end+7] == 0xaa { end += 80 }
        let duration = LogicProjectData.u32(data.bytes, end - 80 + 12)
        step = "region_not_whole_bars"
        guard duration > 0, duration % bar == 0, LogicProjectData.u16(data.bytes, end - 80 + 10) == 0 else { return nil }
        let finish = start + duration / bar
        let app = AXHelpers.axApp(pid: logic)
        let deadline = ContinuousClock.now + .seconds(6)
        func flag(_ e: AXUIElement, _ key: String) -> Bool {
            let value: Bool? = AXHelpers.getAttribute(e, key)
            return value == true
        }
        func capture(_ step: inout String) -> Bool {
            step = "tracks_and_editor_windows"
            guard ProcessUtils.logicProPID() == logic, !Task.isCancelled,
                  let windows: [AXUIElement] = AXHelpers.getAttribute(app, "AXWindows"), windows.count == 2,
                  let editor = windows.first(where: { flag($0, "AXMain") }),
                  let arrange = windows.first(where: { !CFEqual($0, editor) }) else { return false }
            for window in windows {
                guard let doc: String = AXHelpers.getAttribute(window, "AXDocument"),
                      let url = URL(string: doc), url.isFileURL, OfflineProjectEditor.canonical(url).path == project.path else { return false }
            }
            step = "unsaved_changes"
            guard let close: AXUIElement = AXHelpers.getAttribute(arrange, "AXCloseButton"),
                  let dirty: Bool = AXHelpers.getAttribute(close, "AXEdited"), !dirty else { return false }
            var count = 0
            func walk(_ e: AXUIElement, _ depth: Int, _ rows: inout [AXUIElement]) -> Bool {
                count += 1
                guard depth <= 24, count <= 5000, !Task.isCancelled, ContinuousClock.now < deadline,
                      let role = AXHelpers.getRole(e), role != "AXSheet", role != "AXDialog", role != "AXProgressIndicator" else { return false }
                rows.append(e)
                let children: Result<[AXUIElement]?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(e, "AXChildren")
                switch children {
                case .failure(let error): return error.isDefinitiveAbsence
                case .success(let nodes):
                    for child in nodes ?? [] {
                        if !walk(child, depth + 1, &rows) { return false }
                    }
                }
                return true
            }
            var main = [AXUIElement](), edit = [AXUIElement]()
            step = "window_contents"
            guard walk(arrange, 0, &main), walk(editor, 0, &edit) else { return false }
            step = "selected_track"
            let rails = main.filter { AXHelpers.getRole($0) == "AXGroup" && AXLocalePolicy.trackHeadersDescription.matches(AXHelpers.getDescription($0)) }
            let contents = main.filter { AXHelpers.getRole($0) == "AXGroup" && AXLocalePolicy.trackContentExplicit.matches(AXHelpers.getDescription($0)) }
            guard contents.count == 1, let content = contents.first, rails.count == 1, let rail = rails.first,
                  let selected: [AXUIElement] = AXHelpers.getAttribute(rail, "AXSelectedChildren"), selected.count == 1 else { return false }
            let headers = AXHelpers.getChildren(rail).filter { AXHelpers.getRole($0) == "AXLayoutItem" }
            guard let index = headerIndex(objects, object: region.trackObject, row: row, headerCount: headers.count),
                  CFEqual(headers[index], selected[0]),
                  let label = AXHelpers.getDescription(selected[0]), !label.isEmpty,
                  headers.filter({ AXHelpers.getDescription($0) == label }).count == 1
            else { return false }
            for (pane, rows) in [main, edit].enumerated() {
                step = pane == 0 ? "region_in_tracks" : "region_in_editor"
                let clips = rows.filter { AXHelpers.getRole($0) == "AXLayoutItem" && AXHelpers.getDescription($0) == region.name }
                guard clips.count == 1, let clip = clips.first, flag(clip, "AXSelected"),
                      let lane: AXUIElement = AXHelpers.getAttribute(clip, "AXParent"),
                      AXHelpers.getRole(lane) == "AXLayoutArea", pane == 1 || AXHelpers.getDescription(lane) == label,
                      AXHelpers.getChildren(lane).contains(where: { CFEqual($0, clip) }),
                      let help = AXHelpers.getHelp(clip) else { return false }
                if pane == 0 {
                    // With the editor window in front 13.0.1 names no parent for the lane; the content's children do.
                    let parent: AXUIElement? = AXHelpers.getAttribute(lane, "AXParent")
                    guard parent.map({ CFEqual(content, $0) }) ?? true,
                          AXHelpers.getChildren(content).contains(where: { CFEqual($0, lane) }) else { return false }
                    for area in AXHelpers.getChildren(content) where AXHelpers.getRole(area) == "AXLayoutArea" {
                        for item in AXHelpers.getChildren(area) where AXHelpers.getRole(item) == "AXLayoutItem" && !CFEqual(item, clip) {
                            guard let selected: Bool = AXHelpers.getAttribute(item, "AXSelected"), !selected else { return false }
                        }
                    }
                }
                if pane == 1 {
                    let legends = rows.filter { AXHelpers.getRole($0) == "AXStaticText" }.compactMap { AXHelpers.getDescription($0) }
                    step = "track_name_in_editor"
                    guard editorBinds(header: label, others: headers.compactMap { AXHelpers.getDescription($0) }, legends: legends) else { return false }
                }
                step = pane == 0 ? "region_bars_in_tracks" : "region_bars_in_editor"
                guard showsRegion(help, start: start, finish: finish) else { return false }
            }
            step = "flex_pitch_mode"
            let modes = edit.filter { AXHelpers.getRole($0) == "AXPopUpButton" && AXLocalePolicy.flexPitchMode.matches(AXHelpers.getAttribute($0, "AXValue")) }
            let shows = edit.filter { e in
                guard AXHelpers.getRole(e) == "AXCheckBox", let help = AXHelpers.getHelp(e) else { return false }
                return AXLocalePolicy.flexToggle.hasPrefixAny(help)
            }
            guard let clean: Bool = AXHelpers.getAttribute(close, "AXEdited"), !clean else { return false }
            return modes.count == 1 && shows.count == 1 && flag(modes[0], "AXEnabled") &&
                flag(shows[0], "AXEnabled") && flag(shows[0], "AXValue") && ContinuousClock.now < deadline
        }
        guard capture(&step), capture(&step) else { return nil }
        step = "saved_file_changed"
        guard (try? Self.generation(project, data: data, region: region)) == generation,
              (try? OfflineProjectEditor.load(project).bytes) == data.bytes else { return nil }
        return generation
    }
}
