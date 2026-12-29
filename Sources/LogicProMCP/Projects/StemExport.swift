import ApplicationServices
import Foundation

/// Logic's panel behind File > Export > All Tracks as Audio Files.
struct StemPanel {
    let panel: ExportPanel

    func export(
        _ project: String, into folder: String, marker: String, beforePress: ExportRun.Logic.BeforePress
    ) throws {
        do {
            let window = try panel.open(
                [AXLocalePolicy.fileMenuBar, AXLocalePolicy.exportMenuItem, AXLocalePolicy.allTracksAsAudioFilesMenuItem],
                // Its title is that of every Open panel, the user's too.
                isWanted: { panel.identifier($0) == "open-panel" && isOneFilePerTrack(read($0)) }
            )
            try panel.requireAlone(window)
            guard panel.owns(project, window) else {
                throw ExportPanel.Refusal(stage: "project_changed", hint: "Another project came to the front.")
            }
            let token = try panel.reserve(folder, stems: true)
            try panel.createFolder(token, in: window)
            let settings = read(window)
            guard isOneFilePerTrack(settings) else {
                throw ExportPanel.Refusal(stage: "one_file_per_track_not_shown", hint: "The panel does not show One File per Track.")
            }
            try panel.press(window, project: project, name: nil, folder: token) { try beforePress(settings) }
        } catch let refusal as ExportPanel.Refusal {
            throw panel.closing(refusal)
        } catch {
            throw panel.closing(.init(stage: "output_folder_not_writable", hint: error.localizedDescription))
        }
    }

    private func read(_ window: AXUIElement) -> BounceSettings { .read(panel.controls(of: window), panel: panel) }

    private func isOneFilePerTrack(_ settings: BounceSettings) -> Bool {
        settings.controls.contains { AXLocalePolicy.oneFilePerTrackPopupValue.matches($0.value) }
    }
}

/// One file per track of one project. Logic names the files, so they go into a new folder in the
/// destination, where every file is one of this export.
enum StemExport {
    static let timeoutSeconds = 270.0

    struct Outcome: Sendable {
        var state: ProjectBounce.Outcome.State
        var stage: String?
        var hint: String?
        var fired = false
        /// The finished files at their final names.
        var files: [String] = []
        var settings: BounceSettings?
        /// The new folder the stems are in.
        var folder: String?
        var unfinished: String?
    }

    static func perform(project: String, destination: String, tracks: Int, logic: ExportRun.Logic) -> Outcome {
        let staging = ExportStaging.stems(project: project, destination: destination)
        let end = ExportRun(
            logic: logic, staging: staging, project: project, target: destination, asked: [:], timeout: timeoutSeconds,
            press: { try logic.exportStems(project, staging.folder, $0, $1) },
            expectedFiles: tracks, incomplete: { _, files in
                guard files.count == tracks else { return "it holds \(files.count) files for \(tracks) tracks" }
                return files.lazy.compactMap { ExportStaging.unfinished($0, pause: logic.pause) }.first
            }
        ).run()
        switch end {
        case .refused(let problem, _):
            return Outcome(state: .refused, stage: problem.stage, hint: problem.hint + " Nothing was exported.")
        case .uncertain(let problem, let fired, _):
            return Outcome(state: .uncertain, stage: problem.stage, hint: problem.hint, fired: fired,
                           settings: staging.readIntent()?.settings, folder: staging.folder, unfinished: staging.leftovers)
        case .finished(let intent, let made, let fired, _):
            unlink(staging.record)
            return Outcome(state: .verified, fired: fired, files: made, settings: intent.settings, folder: staging.folder)
        }
    }
}
