import Foundation
import MCP
@testable import LogicProMCP
import Testing

/// Bounces and stem exports through Logic's own panels: which file they make, where, and what a second
/// call does when the first one never got its answer.
@Suite("Export by panel")
struct ExportByPanelTests {
    struct Place {
        let scratch: TestScratch
        let root: URL
        let mine: String, other: String, out: String, foreign: String

        init() throws {
            let folder = try TestScratch.directory("export-panel-")
            scratch = folder
            root = scratch.url
            var ready = false
            defer { if !ready { folder.remove() } }
            (mine, other) = (root.path + "/mine/Same.logicx", root.path + "/other/Same.logicx")
            (out, foreign) = (root.path + "/out", root.path + "/other/out")
            for folder in [mine + "/Alternatives/000", other + "/Alternatives/000", out, foreign] {
                try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            }
            for project in [mine, other] { try Data([1]).write(to: URL(fileURLWithPath: project + "/Alternatives/000/ProjectData")) }
            ready = true
        }

        func logic() -> ExportPanelLogicModel { .init(projects: [mine, other], front: 1, rememberedFolder: foreign) }
        func files(_ folder: String) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).sorted() }
        func request(depth: ProjectBounce.BitDepth? = .b24, overwrite: ProjectBounce.Overwrite = .refuse, timeout: Double = 60) -> ProjectBounce.Request {
            .init(projectPath: mine, outputDir: out, filename: "Mix.v1 é", fileType: .wav, bitDepth: depth, sampleRate: 48_000,
                  range: nil, overwrite: overwrite, timeoutSeconds: timeout)
        }
        var target: String { out + "/Mix.v1 é.wav" }
        func save() throws { try Data([1, 2]).write(to: URL(fileURLWithPath: mine + "/Alternatives/000/ProjectData")) }
    }

    @Test(arguments: ["on", "off", "unreadable"])
    func bounceReportsMetronomeWithoutBlocking(_ state: String) throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        var logic = model.logic
        var reads = 0
        logic.metronome = {
            reads += 1
            #expect(model.front == 0 && model.presses == 0)
            return state == "unreadable" ? nil : state == "on"
        }
        let request = place.request()
        let outcome = ProjectBounce.perform(request, logic: logic)
        let result = ProjectBounce.envelope(outcome, request)
        let body = try #require(try JSONSerialization.jsonObject(with: Data(result.message.utf8)) as? [String: Any])
        #expect(reads == 1 && model.presses == 1)
        #expect(body["state"] as? String == "A")
        #expect(body["metronome"] as? String == state)
        #expect((body["advice"] == nil ? "off" : "on") == (state == "on" ? "on" : "off"))
        let refused = ProjectBounce.perform(request, logic: logic)
        #expect(refused.stage == "artifact_exists" && reads == 1 && model.presses == 1)
    }

    @Test func destinationRowsRebuiltAfterDisablingMP3() throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        model.redrawDestinations = true
        let outcome = ProjectBounce.perform(place.request(), logic: model.logic)
        #expect(outcome.state == .verified)
        #expect(!model.mp3)
        #expect(model.presses == 1)
    }

    @Test func unresolvedUniqueOutputPreventsAnotherRender() throws {
        let place = try Place()
        defer { place.scratch.remove() }
        let staging = ExportStaging.bounce(project: place.mine, target: place.target)
        let state = ExportStaging.ProjectState.read(place.mine, unsaved: false)
        let token = "LPM-" + UUID().uuidString
        try staging.write(.init(project: place.mine, target: place.target, asked: [:], state: state,
                                sent: Date(timeIntervalSinceNow: -60), outputToken: token))
        let result = staging.look(asked: [:], state: state, exporting: false, incomplete: { _, _ in nil })
        guard case .unclear(let reason) = result else { Issue.record("An uncollected render must prevent retry"); return }
        #expect(reason.contains(token))
    }

    @Test func replacedStemDirectoryRefusesBeforePress() throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        model.beforeProof = { m in
            let folder = m.rememberedFolder
            try? FileManager.default.moveItem(atPath: folder, toPath: folder + ".old")
            try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
        }
        let answer = StemExport.perform(project: place.mine, destination: place.out, tracks: 2, logic: model.logic)
        #expect(answer.stage == "destination_changed")
        #expect(model.presses == 0)
        #expect(FileManager.default.fileExists(atPath: model.rememberedFolder))
    }

    @Test func failedFolderNameClosesBothOwnedSurfaces() throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        model.rejectFolderWrite = true
        let answer = StemExport.perform(project: place.mine, destination: place.out, tracks: 2, logic: model.logic)
        #expect(answer.stage == "new_folder_unreadable")
        #expect(!model.panelIsOpen())
        #expect(model.presses == 0)
    }

    @Test("New Folder answered with an error while its sheet opened: the stems are exported")
    func newFolderAnsweredWithAnError() throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        model.newFolderAnswersError = true
        let outcome = StemExport.perform(project: place.mine, destination: place.out, tracks: 2, logic: model.logic)
        #expect(outcome.state == .verified)
        #expect(model.presses == 1)
        #expect(!model.panelIsOpen())
    }

    @Test("Create answered with an error while it made and selected the folder: the stems are exported")
    func createAnsweredWithAnError() throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        model.createAnswersError = true
        let outcome = StemExport.perform(project: place.mine, destination: place.out, tracks: 2, logic: model.logic)
        #expect(outcome.state == .verified)
        #expect(model.presses == 1)
        #expect(!model.panelIsOpen())
    }

    @Test("a step after New Folder fails: the run cancels its own sheet, then its own panel")
    func failureAfterNewFolderClosesItsSheetThenItsPanel() throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        (model.newFolderAnswersError, model.rejectFolderWrite) = (true, true)
        let answer = StemExport.perform(project: place.mine, destination: place.out, tracks: 2, logic: model.logic)
        #expect(answer.stage == "new_folder_unreadable")
        #expect(!model.panelIsOpen())
        #expect(model.presses == 0)
        let hint = answer.hint ?? ""
        #expect(!hint.contains("left open"))
    }

    @Test("a sheet this run did not open stays, and the panel under it; the answer names it")
    func sheetOfTheUserStays() throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        model.beforeProof = { $0.userSheet = true }
        let answer = StemExport.perform(project: place.mine, destination: place.out, tracks: 2, logic: model.logic)
        #expect(answer.stage == "unexpected_sheet")
        #expect(model.userSheet)
        #expect(model.userSheetPresses == 0)
        #expect(model.panelIsOpen())
        #expect(model.presses == 0)
        let hint = answer.hint ?? ""
        #expect(hint.contains("A sheet was left open on the export panel."))
    }

    @Test func replacedDeliveredAudioCannotBeRecovered() throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        model.whenPressed = { _ in try? Data([7]).write(to: URL(fileURLWithPath: place.target)) }
        let first = ProjectBounce.perform(place.request(), logic: model.logic)
        #expect(first.stage == "artifact_place_failed")
        let staging = ExportStaging.bounce(project: place.mine, target: place.target)
        let path = try #require(staging.file)
        try FileManager.default.removeItem(atPath: place.target)
        try FileManager.default.moveItem(atPath: path, toPath: path + ".old")
        ExportPanelLogicModel.writePCM(path, seconds: 2, rate: 48000, bits: 24)
        let again = ProjectBounce.perform(place.request(), logic: model.logic)
        #expect(again.stage == "earlier_export_unclear")
        #expect(!FileManager.default.fileExists(atPath: place.target))
        #expect(model.presses == 1)
    }

    @Test func unrelatedStagedAudioCannotBeRecovered() throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        let staging = ExportStaging.bounce(project: place.mine, target: place.target)
        let path = try #require(staging.file)
        model.whenPressed = { _ in ExportPanelLogicModel.writePCM(path, seconds: 2, rate: 48000, bits: 24) }
        let first = ProjectBounce.perform(place.request(), logic: model.logic)
        #expect(first.state == .uncertain)
        let again = ProjectBounce.perform(place.request(), logic: model.logic)
        #expect(again.stage == "earlier_export_unclear")
        #expect(!FileManager.default.fileExists(atPath: place.target))
        #expect(model.presses == 1)
    }

    @Test func replacedStemDirectoryIsNotOurs() throws {
        let place = try Place()
        defer { place.scratch.remove() }
        let capture = try ExportCapture(pid: getpid())
        let folder = place.foreign + "/" + capture.token
        let manager = FileManager.default
        try manager.createDirectory(atPath: folder, withIntermediateDirectories: false)
        try capture.bindFolder(folder)
        #expect(capture.ownsFolder(folder))
        try manager.moveItem(atPath: folder, toPath: folder + ".old")
        try manager.createDirectory(atPath: folder, withIntermediateDirectories: false)
        #expect(!capture.ownsFolder(folder))
    }

    @Test func descriptorCaptureWaitsForClosureAndDeliversBothFiles() throws {
        let place = try Place()
        defer { place.scratch.remove() }
        let capture = try ExportCapture(pid: getpid())
        let paths = ["Left", "Right"].map { place.foreign + "/" + capture.token + "." + $0 + ".wav" }
        for path in paths { ExportPanelLogicModel.writePCM(path, seconds: 1, rate: 48000, bits: 24) }
        let handles = try paths.map { try FileHandle(forReadingFrom: URL(fileURLWithPath: $0)) }
        #expect(capture.closedFiles() == nil)
        for handle in handles { try handle.close() }
        let observed = try #require(capture.closedFiles())
        #expect(Set(observed.map { URL(fileURLWithPath: $0).lastPathComponent }) ==
                Set(paths.map { URL(fileURLWithPath: $0).lastPathComponent }))
        for path in observed {
            let target = place.out + "/" + URL(fileURLWithPath: path).lastPathComponent
            let revision = try #require(ExportStaging.identity(path))
            try capture.deliver(path, to: target, revision: revision)
            #expect(ExportStaging.identity(target) == revision)
        }
        #expect(place.files(place.foreign).isEmpty)
    }

    /// LB-203, Logic 13.0.1: the file under the name was 2011087775 while Logic wrote and 2011087778
    /// afterwards, and the export ended as `result_incomplete`.
    @Test(arguments: ["converted", "whole second", "older", "linked", "resumed", "record without a start"])
    func theFileThatLogicPutsInPlaceAtTheEndIsTheResult(_ kind: String) throws {
        let place = try Place()
        defer { place.scratch.remove() }
        let manager = FileManager.default, other = place.foreign + "/other.wav"
        if kind == "older" {
            ExportPanelLogicModel.writePCM(other, seconds: 1, rate: 48000, bits: 24)
            try manager.setAttributes([.creationDate: Date(timeIntervalSinceNow: -5)], ofItemAtPath: other)
        }
        let capture = try ExportCapture(pid: getpid())
        let path = place.foreign + "/" + capture.token + ".wav"
        ExportPanelLogicModel.writePCM(path, seconds: 1, rate: 44100, bits: 24)
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        #expect(capture.closedFiles() == nil)
        let source = try #require(capture.snapshot())
        try handle.close()
        if kind != "older" { ExportPanelLogicModel.writePCM(other, seconds: 1, rate: 48000, bits: 24) }
        if kind == "whole second" {
            let began = try #require(source.began)
            try manager.setAttributes([.creationDate: Date(timeIntervalSince1970: began.rounded(.down))], ofItemAtPath: other)
        }
        #expect(rename(other, path) == 0)
        if kind == "linked" { try manager.linkItem(atPath: path, toPath: place.foreign + "/second.wav") }
        var reader = capture
        if kind.hasPrefix("re") {
            let kept = ExportCapture.Source(token: source.token, pid: source.pid, files: source.files,
                directory: source.directory, began: kind == "resumed" ? source.began : nil)
            reader = try ExportCapture(pid: getpid(), resuming: kept)
        }
        let ours = ["converted", "whole second", "resumed"].contains(kind)
        guard ours else {
            #expect(reader.closedFiles() == nil)
            return
        }
        let file = try #require(reader.closedFiles()?.first)
        let revision = try #require(ExportStaging.identity(file))
        try reader.deliver(file, to: place.target, revision: revision)
        #expect(ExportStaging.identity(place.target) == revision)
    }

    @Test func exclusiveDeliveryDoesNotReplaceOrTakeAnUnrelatedFile() throws {
        let place = try Place()
        defer { place.scratch.remove() }
        let token = "LPM-" + UUID().uuidString
        let src = place.foreign + "/" + token + ".wav"
        try Data([1]).write(to: URL(fileURLWithPath: src))
        try Data([2]).write(to: URL(fileURLWithPath: place.target))
        let proof = try #require(ExportStaging.identity(src))
        #expect(throws: (any Error).self) { try ExportCapture.move(src, to: place.target, token: token, revision: proof) }
        #expect(throws: (any Error).self) { try ExportCapture.move(src, to: place.out + "/other", token: "different", revision: proof) }
        #expect(try Data(contentsOf: URL(fileURLWithPath: place.target)) == Data([2]))
        #expect(ExportStaging.identity(src) == proof)
    }

    @Test("a project behind another one is bounced to the given folder and name, with the settings read from the window")
    func bouncesTheNamedProject() throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        let outcome = ProjectBounce.perform(place.request(), logic: model.logic)
        #expect(outcome.state == .verified)
        #expect(outcome.path == place.target)
        #expect(model.token.hasPrefix("LPM-"))
        #expect(model.presses == 1)
        #expect(model.front == 0)
        #expect(place.files(place.out) == ["Mix.v1 é.wav"])
        #expect(place.files(place.foreign).isEmpty)
        #expect(!model.mp3)
        #expect(!model.addToProject)
        let settings = try #require(outcome.settings)
        #expect(settings.fileType == "wav")
        #expect(settings.bitDepth == "24")
        #expect(settings.sampleRate == 48_000)
        #expect(settings.start == "1 1 1 1")
        #expect(settings.end == "2 1 1 1")
        #expect(settings.seconds == 2)
        #expect(settings.controls.contains(.init(label: "노멀라이즈:", value: "끔")))
        #expect(outcome.header?.durationSeconds == 2)
    }

    @Test("a setting the caller did not name stays as Logic has it and is in the answer")
    func unnamedSettingStays() throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        model.offersDepths = []
        let outcome = ProjectBounce.perform(place.request(depth: nil), logic: model.logic)
        #expect(outcome.state == .verified)
        #expect(outcome.settings?.bitDepth == "24")
        #expect(!outcome.path.isEmpty)
    }

    @Test("a bounce command that a closed menu still shows as off is read again with the menu open")
    func staleMenuItem() throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        model.itemsStale = true
        #expect(ProjectBounce.perform(place.request(), logic: model.logic).state == .verified)
        #expect(model.presses == 1)
    }

    @Test("the press waits for a confirm button that is still off after the name was written")
    func confirmButtonComesOnLate() throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        model.confirmPause = 2
        #expect(ProjectBounce.perform(place.request(), logic: model.logic).state == .verified)
        #expect(model.presses == 1)
    }

    enum Trouble: CaseIterable {
        case nameChanged, otherProjectInFront, depthNotOffered, depthNotTaken, notOpen
    }

    @Test("whatever fails before the press ends the run: no press, no file in either folder, no panel left", arguments: Trouble.allCases)
    func failureBeforeThePress(_ trouble: Trouble) throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        var request = place.request(depth: .b16)
        var stage = ""
        switch trouble {
        case .nameChanged:
            model.beforeProof = { $0.rename("Something else") }
            stage = "name_changed"
        case .otherProjectInFront:
            model.whenNamed = { $0.front = 1 }
            stage = "project_changed"
        case .depthNotOffered: (model.offersDepths, stage) = (["24비트"], "setting_not_taken")
        case .depthNotTaken: (model.ignoresDepth, stage) = (true, "setting_not_taken")
        case .notOpen:
            request.projectPath = place.root.path + "/none/Same.logicx"
            stage = "project_not_open"
        }
        let before = place.files(place.foreign)
        let outcome = ProjectBounce.perform(request, logic: model.logic)
        #expect(outcome.state == .refused)
        #expect(outcome.stage == stage)
        #expect(!outcome.fired)
        #expect(model.presses == 0)

        #expect(!model.panelIsOpen())
        #expect(place.files(place.out).isEmpty)
        #expect(place.files(place.foreign) == before)
    }

    // MARK: The user's own dialogs

    static let userSave = (title: "저장", identifier: "save-panel")

    enum Moment: CaseIterable { case withTheBounceWindow, withTheFolderPanel, insteadOfTheFolderPanel, whileNaming }

    @Test("a Save As panel the user opens meanwhile is neither filled nor pressed, and nothing else is pressed beside it", arguments: Moment.allCases)
    func usersSavePanel(_ moment: Moment) throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        switch moment {
        case .withTheBounceWindow: model.whenPanelComes = { if $0.open == .bounce { $0.userPanel = Self.userSave } }
        case .withTheFolderPanel: model.whenPanelComes = { if $0.open == .savePanel { $0.userPanel = Self.userSave } }
        case .insteadOfTheFolderPanel:
            model.folderPanelStaysAway = true
            model.whenPanelComes = { if $0.open == .none { $0.userPanel = Self.userSave } }
        case .whileNaming: model.whenNamed = { $0.userPanel = Self.userSave }
        }
        let outcome = ProjectBounce.perform(place.request(), logic: model.logic), hint = outcome.hint ?? ""
        #expect(outcome.state == .refused)
        #expect(outcome.stage == (moment == .insteadOfTheFolderPanel ? "save_panel_missing" : "dialog_beside"))
        let envelope = sharedJSONObject(ProjectBounce.envelope(outcome, place.request()).message)
        do {
            let held = envelope?["safe_to_retry"] as? Bool == false
            #expect(held)
        }
        #expect(model.userPanelPresses == 0)
        #expect(model.userPanel != nil)
        #expect(model.presses == 0)
        #expect(hint.contains("저장"))
        let namesTheBounce = hint.contains("‘Same’ 바운스")
        if moment == .insteadOfTheFolderPanel { #expect(!namesTheBounce) } else { #expect(namesTheBounce) }
        #expect(model.open == [.withTheBounceWindow: .bounce, .insteadOfTheFolderPanel: .none][moment, default: .savePanel])
        #expect(place.files(place.out).isEmpty)
    }

    @Test("an Open panel of the user is not taken for the panel of the stem export", arguments: [false, true])
    func usersOpenPanel(alone: Bool) throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        model.folderPanelStaysAway = alone
        model.whenPanelComes = { $0.userPanel = ("열기", "open-panel") }
        let outcome = StemExport.perform(project: place.mine, destination: place.out, tracks: 2, logic: model.logic)
        #expect(outcome.state == .refused)
        #expect(outcome.stage == (alone ? "panel_missing" : "dialog_beside"))
        #expect(model.userPanelPresses == 0)
        #expect(model.userPanel != nil)
        #expect(model.presses == 0)

    }

    @Test("an open plug-in window is no dialog: a failed export ends at once and does not say that a panel stays")
    func plugInWindow() throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        (model.plugInIsOpen, model.offersDepths) = (true, ["24비트"])
        let outcome = ProjectBounce.perform(place.request(depth: .b16), logic: model.logic)
        #expect(outcome.stage == "setting_not_taken")
        let hint = try #require(outcome.hint)
        #expect(!hint.contains("open"))
        #expect(!model.panelIsOpen())
        #expect(model.clock < 3, "\(model.clock) s")
        model.offersDepths = ["16비트", "24비트"]
        #expect(ProjectBounce.perform(place.request(depth: .b16), logic: model.logic).state == .verified)
    }

    @Test("no pop-up menu stays open after a refusal", arguments: ["opens late", "does not close", "does not take"])
    func popUpMenu(_ trouble: String) throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        switch trouble {
        case "opens late": model.menuDelay = 3
        case "does not close": model.menuStays = true
        default: (model.menuStays, model.ignoresDepth) = (true, true)
        }
        let outcome = ProjectBounce.perform(place.request(depth: .b16), logic: model.logic)
        #expect(outcome.stage == "setting_not_taken")
        model.advance(10)
        #expect(!model.menuOpen)
        #expect(!model.panelIsOpen())
    }

    @Test("an existing file is never replaced without the caller saying so")
    func existingFile() throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        try Data([7]).write(to: URL(fileURLWithPath: place.target))
        #expect(ProjectBounce.perform(place.request(), logic: model.logic).stage == "artifact_exists")
        #expect(model.menuPresses == 0)
        #expect(try Data(contentsOf: URL(fileURLWithPath: place.target)) == Data([7]))
        #expect(ProjectBounce.perform(place.request(overwrite: .replace), logic: model.logic).state == .verified)
        #expect(try Data(contentsOf: URL(fileURLWithPath: place.target)).count > 1000)
    }

    @Test("a file that appears at the target during the render is kept, and so is the bounce")
    func targetAppearsDuringTheRender() throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        model.whenPressed = { _ in try? Data([7]).write(to: URL(fileURLWithPath: place.target)) }
        let outcome = ProjectBounce.perform(place.request(), logic: model.logic)
        #expect(outcome.state == .uncertain)
        #expect(outcome.stage == "artifact_place_failed")
        #expect(try Data(contentsOf: URL(fileURLWithPath: place.target)) == Data([7]))
        let staging = ExportStaging.bounce(project: place.mine, target: place.target)
        #expect(outcome.unfinished == staging.leftovers)
        #expect(place.files(place.out).count == 3)
    }

    // MARK: A call that never got its answer

    /// A first call that pressed Bounce and was gone while Logic rendered on.
    private func interrupted(_ place: Place, _ model: ExportPanelLogicModel) {
        model.renderTime = 100
        let first = ProjectBounce.perform(place.request(timeout: 10), logic: model.logic)
        #expect(first.state == .uncertain)
        #expect(first.stage == "timed_out")
        #expect(first.fired)
        #expect(model.presses == 1)
        #expect(model.exporting)
    }

    @Test("while Logic still renders nothing is started; afterwards the finished file is taken, not made again")
    func resumeWhileRenderingAndAfter() throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        interrupted(place, model)
        let during = ProjectBounce.perform(place.request(), logic: model.logic)
        #expect(during.state == .uncertain)
        #expect(during.stage == "still_exporting")
        #expect(!during.fired)
        model.advance(200)
        let after = ProjectBounce.perform(place.request(), logic: model.logic)
        #expect(after.state == .verified)
        #expect(after.recovered)
        #expect(!after.fired)
        #expect(after.settings?.seconds == 2)
        #expect(model.presses == 1)
        #expect(model.menuPresses == 1)
        #expect(place.files(place.out) == ["Mix.v1 é.wav"])
    }

    @Test("sent, but Logic made no file: it is exported again")
    func sentAndNothingThere() throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        interrupted(place, model)
        model.cancelRender()
        model.renderTime = 1
        #expect(ProjectBounce.perform(place.request(), logic: model.logic).stage == "sent_moments_ago")
        #expect(model.presses == 1)
        let staging = ExportStaging.bounce(project: place.mine, target: place.target)
        var intent = try #require(staging.readIntent())
        intent.sent = Date().addingTimeInterval(-60)
        try staging.write(intent)
        let again = ProjectBounce.perform(place.request(), logic: model.logic)
        #expect(again.state == .verified)
        #expect(again.fired)
        #expect(model.presses == 2)
    }

    enum Doubt: CaseIterable { case savedSince, unsavedNow, cutShort, headerCutShort, otherSettings, neverSent, recordGone }

    @Test("a file that is not proved to be the wanted result is neither placed, nor replaced, nor made again", arguments: Doubt.allCases)
    func doubtfulResult(_ doubt: Doubt) throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        interrupted(place, model)
        let staging = ExportStaging.bounce(project: place.mine, target: place.target)
        if doubt == .cutShort { model.writtenSeconds = 0.5 }
        model.advance(200)
        var request = place.request()
        switch doubt {
        case .savedSince: try place.save()
        case .unsavedNow: model.unsaved = true
        case .cutShort: break
        case .headerCutShort: ExportPanelLogicModel.writePCM(staging.file ?? "", seconds: 1, rate: 48_000, bits: 24, declared: 2)
        case .otherSettings: request = place.request(depth: .b16)
        case .neverSent:
            var intent = try #require(staging.readIntent())
            intent.sent = nil
            try staging.write(intent)
        case .recordGone: try FileManager.default.removeItem(atPath: staging.record)
        }
        let before = place.files(staging.folder)
        let outcome = ProjectBounce.perform(request, logic: model.logic)
        #expect(outcome.state == .uncertain)
        #expect(outcome.stage == "earlier_export_unclear")
        #expect(outcome.unfinished == staging.leftovers)
        #expect(model.presses == 1)
        #expect(!FileManager.default.fileExists(atPath: place.target))
        #expect(place.files(staging.folder) == before)
    }

    @Test("Logic is idle after the press and the file stays short: uncertain, not sent again")
    func shortResult() throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        model.writtenSeconds = 0.5
        let outcome = ProjectBounce.perform(place.request(), logic: model.logic)
        #expect(outcome.state == .uncertain)
        #expect(outcome.stage == "result_incomplete")
        #expect(model.presses == 1)
        #expect(!FileManager.default.fileExists(atPath: place.target))
    }

    @Test("Cycle is put back after the bounce, also by the call that finds the finished file")
    func cycleIsPutBack() throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        var logic = model.logic
        let base = logic.prepare
        var restored: [Bool] = []
        logic.prepare = { _ = try base($0, nil); return $1 == .cycle ? false : nil }
        logic.restoreCycle = { before, project in restored.append(before); return project == place.mine }
        var request = place.request(timeout: 10)
        request = .init(projectPath: request.projectPath, outputDir: request.outputDir, filename: request.filename, fileType: .wav,
                        bitDepth: .b24, sampleRate: 48_000, range: .cycle, overwrite: .refuse, timeoutSeconds: 10)
        model.renderTime = 100
        #expect(ProjectBounce.perform(request, logic: logic).stage == "timed_out")
        #expect(restored.isEmpty)
        model.advance(200)
        let outcome = ProjectBounce.perform(request, logic: logic)
        #expect(outcome.state == .verified)
        let cycle = try #require(outcome.cycleRestored)
        #expect(cycle)
        #expect(restored == [false])
    }

    /// Logic's Cycle, off before the export, and whether it can be put back now.
    final class CycleBox: @unchecked Sendable {
        var isOn = false, canRestore = true
        private(set) var restores = 0
        func attach(_ logic: ExportRun.Logic) -> ExportRun.Logic {
            var logic = logic
            let base = logic.prepare
            logic.prepare = { [self] project, range in
                _ = try base(project, nil)
                let before = isOn
                isOn = range == .cycle
                return before == isOn ? nil : before
            }
            logic.restoreCycle = { [self] before, _ in
                guard canRestore else { return false }
                (isOn, restores) = (before, restores + 1)
                return true
            }
            return logic
        }
    }

    private func cycleRequest(_ place: Place, timeout: Double) -> ProjectBounce.Request {
        .init(projectPath: place.mine, outputDir: place.out, filename: "Mix.v1 é", fileType: .wav, bitDepth: .b24,
              sampleRate: 48_000, range: .cycle, overwrite: .refuse, timeoutSeconds: timeout)
    }

    private func answer(_ place: Place, _ logic: ExportRun.Logic, timeout: Double = 10) throws -> [String: Any] {
        let request = cycleRequest(place, timeout: timeout), text = ProjectBounce.envelope(ProjectBounce.perform(request, logic: logic), request).message
        return try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    @Test("Cycle is put back when the result stays incomplete, and only once")
    func cycleAfterAnIncompleteResult() throws {
        let place = try Place(), model = place.logic(), cycle = CycleBox(), logic = cycle.attach(model.logic)
        defer { place.scratch.remove() }
        model.writtenSeconds = 0.5
        let first = try answer(place, logic, timeout: 60)
        #expect(first["failure_stage"] as? String == "result_incomplete")
        let firstCycle1 = try #require(first["cycle_restored"] as? Bool)
        #expect(firstCycle1)
        #expect(!cycle.isOn)
        cycle.isOn = true
        #expect(try answer(place, logic)["failure_stage"] as? String == "earlier_export_unclear")
        #expect(cycle.isOn, "the user's own change stays")
        #expect(cycle.restores == 1)
    }

    @Test("while Logic renders on, the answer says that Cycle is not put back, and how it was")
    func cycleAfterTheTimeout() throws {
        let place = try Place(), model = place.logic(), cycle = CycleBox(), logic = cycle.attach(model.logic)
        defer { place.scratch.remove() }
        model.renderTime = 100
        for stage in ["timed_out", "still_exporting"] {
            let during = try answer(place, logic)
            #expect(during["failure_stage"] as? String == stage)
            let duringCycle2 = try #require(during["cycle_restored"] as? Bool)
            #expect(!duringCycle2)
            #expect(during["cycle_before"] as? String == "off")
        }
        #expect(cycle.isOn)
        // The next answer tells the user to remove the record, so Cycle has to be back by then.
        model.advance(200)
        try place.save()
        let after = try answer(place, logic)
        #expect(after["failure_stage"] as? String == "earlier_export_unclear")
        let afterCycle3 = try #require(after["cycle_restored"] as? Bool)
        #expect(afterCycle3)
        #expect(!cycle.isOn)
    }

    @Test("a refused export that cannot put Cycle back keeps the state for the next call")
    func cycleAfterARefusal() throws {
        let place = try Place(), model = place.logic(), cycle = CycleBox(), logic = cycle.attach(model.logic)
        defer { place.scratch.remove() }
        model.whenPanelComes = { $0.userPanel = Self.userSave }
        cycle.canRestore = false
        let refused = try answer(place, logic)
        #expect(refused["failure_stage"] as? String == "dialog_beside")
        let refusedCycle4 = try #require(refused["cycle_restored"] as? Bool)
        #expect(!refusedCycle4)
        #expect(refused["cycle_before"] as? String == "off")
        #expect(cycle.isOn)
        model.closeAll()
        cycle.canRestore = true
        let again = try answer(place, logic)
        let againCycle5 = try #require(again["cycle_restored"] as? Bool)
        #expect(againCycle5)
        #expect(!cycle.isOn)
        #expect(place.files(place.out) == ["Mix.v1 é.wav"])
    }

    @Test("a Cycle state that could not be put back is not replaced by the one the export set")
    func cycleKeepsItsFirstState() throws {
        let place = try Place(), model = place.logic(), cycle = CycleBox(), logic = cycle.attach(model.logic)
        defer { place.scratch.remove() }
        model.renderTime = 100
        #expect(try answer(place, logic)["failure_stage"] as? String == "timed_out")
        model.cancelRender()
        model.renderTime = 1
        let staging = ExportStaging.bounce(project: place.mine, target: place.target)
        var intent = try #require(staging.readIntent())
        intent.sent = Date().addingTimeInterval(-60)
        try staging.write(intent)
        cycle.canRestore = false
        model.whenPressed = { _ in cycle.canRestore = true }
        let again = try answer(place, logic)
        let againCycle6 = try #require(again["cycle_restored"] as? Bool)
        #expect(againCycle6)
        #expect(!cycle.isOn)
    }

    // MARK: Stems

    @Test("stems go into a new folder in the destination; a call in between finds them")
    func stems() throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        model.renderTime = 400
        func export() -> StemExport.Outcome { StemExport.perform(project: place.mine, destination: place.out, tracks: 2, logic: model.logic) }
        #expect(export().stage == "timed_out")
        #expect(model.token.hasPrefix("LPM-"))
        #expect(export().stage == "still_exporting")
        model.advance(400)
        let folder = place.out + "/Same stems", outcome = export()
        #expect(outcome.state == .verified)
        #expect(!outcome.fired)
        #expect(outcome.folder == folder)
        #expect(outcome.files == [folder + "/Bass.wav", folder + "/Same.wav"])
        #expect(model.presses == 1)
        #expect(place.files(folder) == ["Bass.wav", "Same.wav"])
        #expect(place.files(place.foreign).isEmpty)
        model.renderTime = 1
        #expect(export().folder == folder + " 2")
        #expect(place.files(folder) == ["Bass.wav", "Same.wav"])
    }

    @Test("Logic's working file beside the stems, removed when it is done, is no result: the stems are delivered")
    func stemsBesideARemovedWorkingFile() throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        model.workingFile = true
        let outcome = StemExport.perform(project: place.mine, destination: place.out, tracks: 2, logic: model.logic)
        #expect(outcome.state == .verified)
        #expect(outcome.files == [place.out + "/Same stems/Bass.wav", place.out + "/Same stems/Same.wav"])
    }

    @Test("a panel that shows its files as a list goes into the new folder and selects nothing: the stems are exported")
    func stemsFromAListView() throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        model.listView = true
        try Data([1]).write(to: URL(fileURLWithPath: place.foreign + "/Earlier.aif"))
        let outcome = StemExport.perform(project: place.mine, destination: place.out, tracks: 2, logic: model.logic)
        #expect(outcome.state == .verified)
        #expect(outcome.files == [place.out + "/Same stems/Bass.wav", place.out + "/Same stems/Same.wav"])
    }

    @Test("a list of an empty folder leaves no way to find the new folder: refused and named, with nothing left open")
    func stemsFromAListOfAnEmptyFolder() throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        model.listView = true
        let answer = StemExport.perform(project: place.mine, destination: place.out, tracks: 2, logic: model.logic)
        #expect(answer.stage == "new_folder_unverified")
        #expect(!model.panelIsOpen())
        #expect(model.presses == 0)
        let hint = answer.hint ?? ""
        #expect(hint.contains("shows its files as a list"))
    }

    @Test("stems of a project that was saved since are not taken")
    func stemsOfASavedProject() throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        model.renderTime = 400
        func export() -> StemExport.Outcome { StemExport.perform(project: place.mine, destination: place.out, tracks: 2, logic: model.logic) }
        #expect(export().stage == "timed_out")
        model.advance(400)
        try place.save()
        #expect(export().stage == "earlier_export_unclear")
        #expect(model.presses == 1)
    }

    @Test("fewer files than tracks is not a finished export")
    func missingStem() throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        model.stems = ["Same"]
        let outcome = StemExport.perform(project: place.mine, destination: place.out, tracks: 2, logic: model.logic)
        #expect(outcome.state == .uncertain)
        #expect(outcome.stage == "result_incomplete")
        #expect(outcome.unfinished == place.out + "/Same stems")
    }

    @Test("Logic's panels are left on the remembered folder, and nothing of the export stays beside the result")
    func rememberedFolder() throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        #expect(ProjectBounce.perform(place.request(), logic: model.logic).state == .verified)
        #expect(model.rememberedFolder == place.foreign)
        #expect(place.files(place.out) == ["Mix.v1 é.wav"])
    }

    @Test("a destination that cannot be written is refused before Logic is touched")
    func unwritableDestination() throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: place.out)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: place.out) }
        let outcome = ProjectBounce.perform(place.request(), logic: model.logic)
        #expect(outcome.state == .refused)
        #expect(outcome.stage == "output_folder_not_writable")
        #expect(model.menuPresses == 0)
    }

    // MARK: Range

    @Test("a project bounce covers the whole project, whatever is selected in it")
    func wholeProjectDespiteASelection() throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        (model.projectEnd, model.range) = (512, (52, 56)) // bar 14 of 128
        var request = place.request()
        request.range = .project
        let outcome = ProjectBounce.perform(request, logic: CycleBox().attach(model.logic))
        #expect(outcome.state == .verified)
        #expect(model.range == (0, 512))
        #expect(model.rangeSteps < 40)
        let settings = try #require(sharedJSONObject(ProjectBounce.envelope(outcome, request).message)?["settings"] as? [String: Any])
        #expect(settings["start"] as? String == "1 1 1 1" && settings["end"] as? String == "129 1 1 1")
        let whole = try #require(settings["whole_project"] as? Bool)
        #expect(whole)
    }

    @Test("a range that cannot be set to the project is refused before the bounce, and named")
    func rangeNotTaken() throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        (model.projectEnd, model.range, model.rangeIsStuck) = (512, (4, 8), true)
        var request = place.request()
        request.range = .project
        let outcome = ProjectBounce.perform(request, logic: CycleBox().attach(model.logic))
        #expect(outcome.state == .refused && outcome.stage == "range_not_project" && !outcome.fired)
        let hint = try #require(outcome.hint)
        #expect(hint.contains("2 1 1 1 to 3 1 1 1"))
        #expect(model.presses == 0 && model.open == .none && place.files(place.out).isEmpty)
    }

    @Test("a cancel while the range is set is answered as a cancel, with nothing bounced and no window left")
    func cancelledRange() async throws {
        let place = try Place(), model = place.logic()
        defer { place.scratch.remove() }
        (model.projectEnd, model.range) = (512, (52, 56))
        model.whenStepped = { withUnsafeCurrentTask { $0?.cancel() } }
        var request = place.request()
        request.range = .project
        let asked = request, logic = CycleBox().attach(model.logic)
        let outcome = await Task { ProjectBounce.perform(asked, logic: logic) }.value
        #expect(outcome.state == .refused && outcome.stage == "cancelled" && !outcome.fired)
        #expect(model.rangeSteps == 1 && model.presses == 0 && model.open == .none)
    }

    @Test("a selection's and an unnamed range leave Start and End as Logic shows them, and the answer says so")
    func rangeLeftAlone() throws {
        for range in [ProjectBounce.Range.selection, nil] {
            let place = try Place(), model = place.logic()
            defer { place.scratch.remove() }
            (model.projectEnd, model.range) = (512, (4, 8))
            var request = place.request()
            request.range = range
            let outcome = ProjectBounce.perform(request, logic: CycleBox().attach(model.logic))
            #expect(outcome.state == .verified && model.rangeSteps == 0)
            let shown = try #require(outcome.settings)
            let whole = try #require(shown.wholeProject)
            #expect(shown.start == "2 1 1 1" && !whole)
        }
    }

    // MARK: Reading the window

    @Test("numbers and times are read in any language")
    func readings() {
        #expect(BounceSettings.bitDepth(of: "32비트 부동소수") == "32f")
        #expect(BounceSettings.bitDepth(of: "16-bit") == "16")
        #expect(BounceSettings.sampleRate(of: "44,1 kHz") == 44_100)
        #expect(BounceSettings.sampleRate(of: "192kHz") == 192_000)
        #expect(BounceSettings.seconds(in: "582KB의 여유 디스크 공간 필요(재생 시간 0:02)") == 2)
        #expect(BounceSettings.seconds(in: "1.2 GB (1:02:03)") == 3723)
        #expect(BounceSettings.seconds(in: "Requiert 582KB d’espace disque libre (durée 1\u{A0}h\u{A0}02)") == 62)
        #expect(BounceSettings.seconds(in: "1 1 1 1") == nil)
    }
}
