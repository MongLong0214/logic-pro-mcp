import Foundation
import MCP
import Testing
@testable import LogicProMCP

private func scannedStemSubjects(for project: URL) -> ProjectExportStemSubjectInventory {
    .scanned(
        projectPath: project.path,
        subjects: [
            ProjectExportStemSubject(index: 0, name: "Studio Grand"),
            ProjectExportStemSubject(index: 1, name: "Bass / DI"),
        ]
    )
}

private final class ReadableThenUnreadableStemDirectoryFileManager: FileManager {
    private let destination: String
    private let readableEnumerations: Int
    private var enumerationCount = 0

    init(destination: String, readableEnumerations: Int) {
        self.destination = destination
        self.readableEnumerations = readableEnumerations
        super.init()
    }

    override func contentsOfDirectory(atPath path: String) throws -> [String] {
        guard path == destination else {
            return try super.contentsOfDirectory(atPath: path)
        }
        enumerationCount += 1
        guard enumerationCount <= readableEnumerations else {
            throw CocoaError(.fileReadNoPermission)
        }
        return try super.contentsOfDirectory(atPath: path)
    }
}

@Suite("#369 late-bound stem plan and export")
struct Issue369StemExportTests {
    @Test("Korean all-tracks audio-file leaf resolves")
    func koreanAllTracksStemLeafResolves() {
        let resolves = AXLocalePolicy.allTracksAsAudioFilesMenuItem.matches("모든 트랙을 오디오 파일로…")
        #expect(resolves)
    }

    @Test("Korean selection-rewritten single-track audio-file leaf is rejected")
    func koreanSingleTrackStemLeafIsRejected() {
        let resolves = AXLocalePolicy.allTracksAsAudioFilesMenuItem.matches("1개의 트랙을 오디오 파일로…")
        #expect(!resolves)
    }

    @Test("Korean selection-range audio-file leaf is rejected")
    func koreanSelectionRangeStemLeafIsRejected() {
        let resolves = AXLocalePolicy.allTracksAsAudioFilesMenuItem.matches("선택 범위를 오디오 파일로…")
        #expect(!resolves)
    }

    @Test("panel refusal becomes State C with write_attempted false")
    func panelRefusalMapsToStateC() async throws {
        let projectRoot = try makeExecTempDir()
        let outputRoot = try makeExecTempDir()
        let project = try makeLogicxProject(in: projectRoot, named: "Stem Panel Refusal")
        let router = await makeExportRouter()
        var options = fastOptions(identity: { project.path })
        options.stems = { _, _, _ in .init(state: .refused, stage: "folder_not_proved", hint: "No.") }

        let run = await ProjectExportExecutor.run(
            params: [
                "project": .string(project.path),
                "output_root": .string(outputRoot.path),
                "artifact": .string("stem"),
                "confirmed": .bool(true),
            ],
            router: router,
            resume: false,
            options: options,
            stemSubjects: scannedStemSubjects(for: project)
        )

        let artifact = try #require(run.projects.first?.artifacts.first)
        let stateC = artifact.state == "C"
        #expect(stateC)
        let writeWasNotAttempted = !artifact.writeAttempted
        #expect(writeWasNotAttempted)
        #expect(artifact.error == "folder_not_proved: No.")
    }

    @Test("silent late-bound stem is State B after analyzer verification")
    func silentStemFailsVerification() async throws {
        let projectRoot = try makeExecTempDir()
        let outputRoot = try makeExecTempDir()
        let project = try makeLogicxProject(in: projectRoot, named: "Stem Silence")
        let output = outputRoot.appendingPathComponent("opaque-silent.wav")
        let router = await makeExportRouter()
        var options = fastOptions(identity: { project.path })
        options.stems = { _, _, _ in
            _ = try? writeSilentWav(at: output)
            return .init(state: .verified, fired: true, files: [output.path])
        }

        let run = await ProjectExportExecutor.run(
            params: [
                "project": .string(project.path),
                "output_root": .string(outputRoot.path),
                "artifact": .string("stem"),
                "confirmed": .bool(true),
            ],
            router: router,
            resume: false,
            options: options,
            stemSubjects: scannedStemSubjects(for: project)
        )

        let artifacts = try #require(run.projects.first?.artifacts)
        let oneResultPerSubject = artifacts.count == 2
        #expect(oneResultPerSubject)
        let unverified = artifacts.allSatisfy { $0.state == "B" && !$0.verified }
        #expect(unverified)
        let observation = try #require(artifacts.first?.observedStemOutputs?.first)
        let silenceWasObserved = (observation.reason ?? "").contains("near_silent_output")
        #expect(silenceWasObserved)
        let countMismatch = try #require(artifacts.first?.reason).contains("1 files for 2 tracks")
        #expect(countMismatch)
        let notCompleted = run.status != "completed"
        #expect(notCompleted)
    }

    @Test("an empty scanned subject list is refused before a stem plan is published")
    func emptyStemSubjectsAreRefused() throws {
        let project = try makeExportPlannerProject(named: "Empty Stem Subjects")
        let outputRoot = try makeExportPlannerDirectory()
        var failure: String?

        do {
            _ = try ProjectExportPlanner.plan(
                params: [
                    "project": .string(project.path),
                    "output_root": .string(outputRoot.path),
                    "artifact": .string("stem"),
                ],
                stemSubjects: .scanned(projectPath: project.path, subjects: [])
            )
        } catch {
            failure = String(describing: error)
        }

        let refusal = try #require(failure)
        let emptySubjectReason = refusal.contains("stem_subject_list_empty")
        #expect(emptySubjectReason)
    }

    @Test("the immediately-pre-export collision snapshot is authoritative")
    func stemCollisionAppearingAfterPreflightPreventsPanelDrive() async throws {
        let projectRoot = try makeExecTempDir()
        let outputRoot = try makeExecTempDir()
        let project = try makeLogicxProject(in: projectRoot, named: "Concurrent Collision")
        let collision = outputRoot.appendingPathComponent("writer-race.wav")
        let panelReached = BoolFlag()
        let opened = BoolFlag()
        let router = await makeExportRouter(openSideEffect: {
            opened.set()
            try? Data("other writer".utf8).write(to: collision)
        })
        var options = fastOptions(identity: { opened.isSet ? project.path : nil })
        options.stems = { _, _, _ in
            panelReached.set()
            return .init(state: .verified, fired: true, files: [])
        }

        let run = await ProjectExportExecutor.run(
            params: [
                "project": .string(project.path),
                "output_root": .string(outputRoot.path),
                "artifact": .string("stem"),
                "confirmed": .bool(true),
            ],
            router: router,
            resume: false,
            options: options,
            stemSubjects: scannedStemSubjects(for: project)
        )

        #expect(!panelReached.isSet)
        let artifacts = try #require(run.projects.first?.artifacts)
        #expect(artifacts.count == 2)
        let authoritativeRefusal = artifacts.allSatisfy {
            $0.state == "C" && ($0.error ?? "").contains("overwrite_blocked")
        }
        #expect(authoritativeRefusal)
    }

    @Test("stem plan publishes late-bound destination and live subjects")
    func stemPlanIsLateBound() throws {
        let project = try makeExportPlannerProject(named: "Stem Plan")
        let outputRoot = try makeExportPlannerDirectory()
        let plan = try ProjectExportPlanner.plan(
            params: [
                "project": .string(project.path),
                "output_root": .string(outputRoot.path),
                "artifact": .string("stem"),
            ],
            stemSubjects: scannedStemSubjects(for: project)
        )

        let artifact = try #require(plan.projects.first?.expectedArtifacts.first)
        let lateBound = artifact.filenamesLateBound == true
        #expect(lateBound)
        #expect(artifact.destination == outputRoot.path)
        let subjects = try #require(artifact.subjects)
        #expect(subjects.map(\.index) == [0, 1])
        #expect(subjects.map(\.name) == ["Studio Grand", "Bass / DI"])
        let noFilenamePromise = !artifact.path.hasSuffix(".wav")
        #expect(noFilenamePromise)
    }

    @Test("fail_if_exists refuses a stem destination containing audio")
    func failIfExistsRefusesExistingDestinationAudio() throws {
        let project = try makeExportPlannerProject(named: "Stem Collision")
        let outputRoot = try makeExportPlannerDirectory()
        try Data("old audio".utf8).write(to: outputRoot.appendingPathComponent("old.aif"))
        let plan = try ProjectExportPlanner.plan(
            params: [
                "project": .string(project.path),
                "output_root": .string(outputRoot.path),
                "artifact": .string("stem"),
            ],
            stemSubjects: scannedStemSubjects(for: project)
        )

        let artifact = try #require(plan.projects.first?.expectedArtifacts.first)
        let degraded = plan.status == "degraded"
        #expect(degraded)
        let blocked = artifact.verification.issues.contains("stem_destination_contains_audio")
        #expect(blocked)
        let reason = try #require(artifact.planningReason)
        let reasonExplainsWhy = reason.contains("filenames are late-bound")
        #expect(reasonExplainsWhy)
    }

    @Test("stem collision rule is top-level suffix-qualified entries, not parsed audio")
    func stemCollisionRuleIsExplicitAndShared() throws {
        let project = try makeExportPlannerProject(named: "Stem Entry Rule")
        let outputRoot = try makeExportPlannerDirectory()
        try Data("plain text with wav suffix".utf8).write(to: outputRoot.appendingPathComponent("blocks.wav"))
        try Data("not eligible".utf8).write(to: outputRoot.appendingPathComponent("ignored.flac"))
        let nested = outputRoot.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("nested should be ignored".utf8).write(to: nested.appendingPathComponent("nested.aif"))

        let plan = try ProjectExportPlanner.plan(
            params: [
                "project": .string(project.path),
                "output_root": .string(outputRoot.path),
                "artifact": .string("stem"),
            ],
            stemSubjects: scannedStemSubjects(for: project)
        )

        let artifact = try #require(plan.projects.first?.expectedArtifacts.first)
        let exactlyOneEligibleEntry = artifact.verification.existingAudioFileCount == 1
        #expect(exactlyOneEligibleEntry)
        let blocked = artifact.verification.issues.contains("stem_destination_contains_audio")
        #expect(blocked)
        let rule = artifact.analysis["eligible_output_rule"]
        let publishedRule = rule == "top-level non-directory entry with suffix wav|wave|aif|aiff|aifc|m4a|mp3"
        #expect(publishedRule)
    }

    @Test("unreadable stem destination is refused instead of treated as empty")
    func unreadableStemDestinationRefuses() throws {
        let project = try makeExportPlannerProject(named: "Stem Unreadable")
        let outputRoot = try makeExportPlannerDirectory()
        let fileManager = UnreadableDirectoryFileManager(unreadablePath: outputRoot.path)

        var failure: String?
        do {
            _ = try ProjectExportPlanner.plan(
                params: [
                    "project": .string(project.path),
                    "output_root": .string(outputRoot.path),
                    "artifact": .string("stem"),
                ],
                fileManager: fileManager,
                stemSubjects: scannedStemSubjects(for: project)
            )
        } catch {
            failure = String(describing: error)
        }

        let refusal = try #require(failure)
        let refusesUnreadableDestination = refusal.contains("stem_destination_unreadable")
        #expect(refusesUnreadableDestination)
    }

    @Test("stem plans refuse unavailable subjects and batch projects rather than degrading")
    func stemPlanRefusesUnsupportedReach() throws {
        let project = try makeExportPlannerProject(named: "Stem Reach")
        let secondProject = try makeExportPlannerProject(named: "Stem Reach Second")
        let outputRoot = try makeExportPlannerDirectory()

        #expect(throws: ExportPlanError.self) {
            _ = try ProjectExportPlanner.plan(params: [
                "project": .string(project.path),
                "output_root": .string(outputRoot.path),
                "artifact": .string("stem"),
            ])
        }
        #expect(throws: ExportPlanError.self) {
            _ = try ProjectExportPlanner.plan(
                params: [
                    "projects": .array([.string(project.path), .string(secondProject.path)]),
                    "output_root": .string(outputRoot.path),
                    "artifact": .string("stem"),
                ],
                stemSubjects: scannedStemSubjects(for: project)
            )
        }
    }

    @Test("stem results retain observed analyzer evidence without inventing track bindings")
    func stemResultsArePerSubjectAndUnbound() async throws {
        let projectRoot = try makeExecTempDir()
        let outputRoot = try makeExecTempDir()
        let project = try makeLogicxProject(in: projectRoot, named: "Stem Unbound")
        let first = outputRoot.appendingPathComponent("opaque-first.wav")
        let second = outputRoot.appendingPathComponent("opaque-second.wav")
        let router = await makeExportRouter()
        var options = fastOptions(identity: { project.path })
        options.stems = { _, _, _ in
            _ = try? writeToneWav(at: first)
            _ = try? writeToneWav(at: second)
            return .init(state: .verified, fired: true, files: [first.path, second.path])
        }

        let run = await ProjectExportExecutor.run(
            params: [
                "project": .string(project.path),
                "output_root": .string(outputRoot.path),
                "artifact": .string("stem"),
                "confirmed": .bool(true),
            ],
            router: router,
            resume: false,
            options: options,
            stemSubjects: scannedStemSubjects(for: project)
        )

        let artifacts = try #require(run.projects.first?.artifacts)
        let oneResultPerPopulatedTrack = artifacts.count == 2
        #expect(oneResultPerPopulatedTrack)
        let subjectsAreExplicit = artifacts.compactMap(\.subject).map(\.index) == [0, 1]
        #expect(subjectsAreExplicit)
        let allRemainUnbound = artifacts.allSatisfy {
            $0.state == "B" && ($0.reason ?? "").contains("file_binding_unestablished")
        }
        #expect(allRemainUnbound)
        let observations = try #require(artifacts.first?.observedStemOutputs)
        let bothOutputsObservedAfterExport = observations.map(\.path) == [first.path, second.path]
        #expect(bothOutputsObservedAfterExport)
        let observationsVerified = observations.allSatisfy(\.verified)
        #expect(observationsVerified)
        let runNeverClaimsCompleted = run.status != "completed"
        #expect(runNeverClaimsCompleted)
    }

    @Test("pre-existing stem audio produces one refusal per populated subject")
    func preexistingStemAudioRetainsSubjectCardinality() async throws {
        let projectRoot = try makeExecTempDir()
        let outputRoot = try makeExecTempDir()
        let project = try makeLogicxProject(in: projectRoot, named: "Scoped Collision")
        try Data("old".utf8).write(to: outputRoot.appendingPathComponent("old.aif"))

        let run = await ProjectExportExecutor.run(
            params: [
                "project": .string(project.path),
                "output_root": .string(outputRoot.path),
                "artifact": .string("stem"),
                "confirmed": .bool(true),
            ],
            router: await makeExportRouter(),
            resume: false,
            options: fastOptions(identity: { project.path }),
            stemSubjects: scannedStemSubjects(for: project)
        )

        let artifacts = try #require(run.projects.first?.artifacts)
        #expect(artifacts.count == 2)
        let scopedFailures = artifacts.allSatisfy {
            $0.state == "C" && $0.subject != nil && ($0.error ?? "").contains("overwrite_blocked")
        }
        #expect(scopedFailures)
    }

    @Test("confirmation-required stem runs retain one result per populated subject")
    func confirmationRequiredStemRetainsSubjectCardinality() async throws {
        let projectRoot = try makeExecTempDir()
        let outputRoot = try makeExecTempDir()
        let project = try makeLogicxProject(in: projectRoot, named: "Scoped Confirmation")

        let run = await ProjectExportExecutor.run(
            params: [
                "project": .string(project.path),
                "output_root": .string(outputRoot.path),
                "artifact": .string("stem"),
            ],
            router: await makeExportRouter(),
            resume: false,
            options: fastOptions(identity: { project.path }),
            stemSubjects: scannedStemSubjects(for: project)
        )

        #expect(run.status == "confirmation_required")
        let artifacts = try #require(run.projects.first?.artifacts)
        #expect(artifacts.count == 2)
        let scopedConfirmation = artifacts.allSatisfy {
            $0.subject != nil && $0.error == "confirmation_required" && !$0.writeAttempted
        }
        #expect(scopedConfirmation)
    }

    @Test("a destination that becomes unreadable after planning refuses every subject")
    func stemReadabilityTransitionRetainsSubjectCardinality() async throws {
        let projectRoot = try makeExecTempDir()
        let outputRoot = try makeExecTempDir()
        let project = try makeLogicxProject(in: projectRoot, named: "Readability Transition")
        let fileManager = ReadableThenUnreadableStemDirectoryFileManager(
            destination: outputRoot.path,
            readableEnumerations: 2
        )
        let panelReached = BoolFlag()
        var options = fastOptions(identity: { project.path })
        options.fileManager = fileManager
        options.stems = { _, _, _ in
            panelReached.set()
            return .init(state: .verified, fired: true, files: [])
        }

        let run = await ProjectExportExecutor.run(
            params: [
                "project": .string(project.path),
                "output_root": .string(outputRoot.path),
                "artifact": .string("stem"),
                "confirmed": .bool(true),
            ],
            router: await makeExportRouter(),
            resume: false,
            options: options,
            stemSubjects: scannedStemSubjects(for: project)
        )

        #expect(!panelReached.isSet)
        let artifacts = try #require(run.projects.first?.artifacts)
        #expect(artifacts.count == 2)
        let unreadableRefusals = artifacts.allSatisfy {
            $0.subject != nil && ($0.error ?? "").contains("overwrite_check_unavailable")
        }
        #expect(unreadableRefusals)
    }

    @Test("skip_existing refuses the stem plan instead of returning a degraded manifest")
    func skipExistingStemRefused() throws {
        let project = try makeExportPlannerProject(named: "Stem Skip")
        let outputRoot = try makeExportPlannerDirectory()
        #expect(throws: ExportPlanError.self) {
            _ = try ProjectExportPlanner.plan(
                params: [
                    "project": .string(project.path),
                    "output_root": .string(outputRoot.path),
                    "artifact": .string("stem"),
                    "collision_policy": .string("skip_existing"),
                ],
                stemSubjects: scannedStemSubjects(for: project)
            )
        }
    }
}
