import Foundation
import MCP
@testable import LogicProMCP
import Testing

/// Bounces and stem exports through Logic's own panels: which file they make, where, and what a second
/// call does when the first one never got its answer.
@Suite("Export by panel")
struct ExportByPanelTests {
    struct Place {
        let root: URL
        let mine: String, other: String, out: String, foreign: String

        init() throws {
            root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("export-panel-\(UUID().uuidString)")
            (mine, other) = (root.path + "/mine/Same.logicx", root.path + "/other/Same.logicx")
            (out, foreign) = (root.path + "/out", root.path + "/other/out")
            for folder in [mine + "/Alternatives/000", other + "/Alternatives/000", out, foreign] {
                try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            }
            for project in [mine, other] { try Data([1]).write(to: URL(fileURLWithPath: project + "/Alternatives/000/ProjectData")) }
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

    @Test("a project behind another one is bounced to the given folder and name, with the settings read from the window")
    func bouncesTheNamedProject() throws {
        let place = try Place(), model = place.logic()
        let outcome = ProjectBounce.perform(place.request(), logic: model.logic)
        #expect(outcome.state == .verified)
        #expect(outcome.path == place.target)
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
        model.offersDepths = []
        let outcome = ProjectBounce.perform(place.request(depth: nil), logic: model.logic)
        #expect(outcome.state == .verified)
        #expect(outcome.settings?.bitDepth == "24")
        #expect(!outcome.path.isEmpty)
    }

    @Test("a bounce command that a closed menu still shows as off is read again with the menu open")
    func staleMenuItem() throws {
        let place = try Place(), model = place.logic()
        model.itemsStale = true
        #expect(ProjectBounce.perform(place.request(), logic: model.logic).state == .verified)
        #expect(model.presses == 1)
    }

    @Test("the press waits for a confirm button that is still off after the folder sheet closed")
    func confirmButtonComesOnLate() throws {
        let place = try Place(), model = place.logic()
        model.confirmPause = 2
        #expect(ProjectBounce.perform(place.request(), logic: model.logic).state == .verified)
        #expect(model.presses == 1)
    }

    enum Trouble: CaseIterable {
        case folderSheetMissing, sameLastNameElsewhere, foreignFolderStays, nameChanged, otherProjectInFront, depthNotOffered, depthNotTaken, notOpen
    }

    @Test("whatever fails before the press ends the run: no press, no file in either folder, no panel left", arguments: Trouble.allCases)
    func failureBeforeThePress(_ trouble: Trouble) throws {
        let place = try Place(), model = place.logic()
        var request = place.request(depth: .b16)
        var stage = ""
        switch trouble {
        case .folderSheetMissing: (model.folderSheetOpens, stage) = (false, "folder_sheet_missing")
        case .sameLastNameElsewhere:
            // The panel ends on a folder of the same last name in another place, which holds the same record.
            let record = ExportStaging.bounce(project: place.mine, target: place.target).record as NSString
            try Data().write(to: URL(fileURLWithPath: place.foreign + "/" + record.lastPathComponent))
            (model.folderSheetArrivesAt, stage) = (place.foreign, "folder_not_proved")
        case .foreignFolderStays: (model.folderSheetArrivesAt, stage) = (place.root.path + "/other", "folder_not_proved")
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
        if trouble == .folderSheetMissing { #expect(model.keys == [.goToFolder]) }
        #expect(!model.panelIsOpen())
        #expect(place.files(place.out).isEmpty)
        #expect(place.files(place.foreign) == before)
    }

    @Test("an existing file is never replaced without the caller saying so")
    func existingFile() throws {
        let place = try Place(), model = place.logic()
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

    // MARK: Stems

    @Test("stems go into a new folder in the destination; a call in between finds them")
    func stems() throws {
        let place = try Place(), model = place.logic()
        model.renderTime = 400
        func export() -> StemExport.Outcome { StemExport.perform(project: place.mine, destination: place.out, tracks: 2, logic: model.logic) }
        #expect(export().stage == "timed_out")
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

    @Test("stems of a project that was saved since are not taken")
    func stemsOfASavedProject() throws {
        let place = try Place(), model = place.logic()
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
        model.stems = ["Same"]
        let outcome = StemExport.perform(project: place.mine, destination: place.out, tracks: 2, logic: model.logic)
        #expect(outcome.state == .uncertain)
        #expect(outcome.stage == "result_incomplete")
        #expect(outcome.unfinished == place.out + "/Same stems")
    }

    @Test("Logic's panels are left on the folder the caller named, and nothing of the export stays beside the result")
    func rememberedFolder() throws {
        let place = try Place(), model = place.logic()
        #expect(ProjectBounce.perform(place.request(), logic: model.logic).state == .verified)
        #expect(model.rememberedFolder == place.out)
        #expect(place.files(place.out) == ["Mix.v1 é.wav"])
    }

    @Test("a destination that cannot be written is refused before Logic is touched")
    func unwritableDestination() throws {
        let place = try Place(), model = place.logic()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: place.out)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: place.out) }
        let outcome = ProjectBounce.perform(place.request(), logic: model.logic)
        #expect(outcome.state == .refused)
        #expect(outcome.stage == "output_folder_not_writable")
        #expect(model.menuPresses == 0)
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
        #expect(BounceSettings.seconds(in: "1 1 1 1") == nil)
    }
}
