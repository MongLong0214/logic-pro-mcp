import Foundation
import MCP
import Testing
@testable import LogicProMCP

@Suite("Project export guarded execution")
struct ProjectExportExecutionTests {
    private func exportFolder() throws -> (URL, TestScratch) {
        let scratch = try TestScratch.directory("logicpromcp-export-exec-")
        return (scratch.url, scratch)
    }

    @Test("full run opens, finds the project by its path, bounces, and records each artifact as State A")
    func fullRunVerifiesAndRecords() async throws {
        let (projDir, projDirFolder) = try exportFolder()
        defer { projDirFolder.remove() }
        let (outputRoot, outputRootFolder) = try exportFolder()
        defer { outputRootFolder.remove() }
        let project = try makeLogicxProject(in: projDir, named: "Run Song")
        let bouncePath = plannedArtifactPath(outputRoot: outputRoot, displayName: "Run Song", kind: "bounce")

        let router = await makeExportRouter()
        var options = fastOptions(identity: { project.path })
        options.bounce = { request in
            _ = try? writeToneWav(at: URL(fileURLWithPath: bouncePath))
            return bounceOutcome(request)
        }

        let run = await ProjectExportExecutor.run(
            params: [
                "projects": .array([.string(project.path)]),
                "output_root": .string(outputRoot.path),
                "artifacts": .array([.string("bounce")]),
                "confirmed": .bool(true),
            ],
            router: router,
            resume: false,
            options: options
        )

        #expect(run.schema == "logic_pro_mcp_export_run.v1")
        #expect(run.confirmed)
        #expect(run.status == "completed")
        #expect(run.artifactsTotal == 1)
        #expect(run.artifactsVerified == 1)
        #expect(run.artifactsFailed == 0)
        #expect(run.artifactsUncertain == 0)

        let runProject = try #require(run.projects.first)
        #expect(runProject.opened)
        #expect(runProject.identityVerified)
        #expect(runProject.observedProjectPath == project.path)

        let artifact = try #require(runProject.artifacts.first)
        #expect(artifact.state == "A")
        #expect(artifact.verified)
        #expect(artifact.bounceFired)
        #expect(artifact.error == nil)
        let evidence = try #require(artifact.evidence)
        #expect(evidence.exists)
        #expect(evidence.fileSizeBytes > 0)
        #expect(evidence.durationSeconds > 0.1)
        #expect(evidence.verificationStatus == "pass")
        #expect(evidence.source == "audio_analyzer")
        // The artifact file actually exists on disk — State A is not fabricated.
        #expect(FileManager.default.fileExists(atPath: bouncePath))
    }

    @Test("resume skips already-present+verified artifacts and produces only the rest")
    func resumeSkipsVerifiedAndCompletesRest() async throws {
        let (projDir, projDirFolder) = try exportFolder()
        defer { projDirFolder.remove() }
        let (outputRoot, outputRootFolder) = try exportFolder()
        defer { outputRootFolder.remove() }
        let project = try makeLogicxProject(in: projDir, named: "Resume Song")
        let bouncePath = plannedArtifactPath(outputRoot: outputRoot, displayName: "Resume Song", kind: "bounce")
        let previewPath = plannedArtifactPath(outputRoot: outputRoot, displayName: "Resume Song", kind: "preview")

        // Pre-stage the bounce artifact as a verifiable file — it must be SKIPPED.
        try writeToneWav(at: URL(fileURLWithPath: bouncePath))

        // The bounce route writes whichever known-path artifact is still missing (the preview).
        let router = await makeExportRouter()
        var options = fastOptions(identity: { project.path })
        options.bounce = { request in
            _ = try? writeToneWav(at: URL(fileURLWithPath: previewPath))
            return bounceOutcome(request)
        }

        let run = await ProjectExportExecutor.run(
            params: [
                "projects": .array([.string(project.path)]),
                "output_root": .string(outputRoot.path),
                // skip_existing so the already-present bounce is not a fail_if_exists collision.
                "collision_policy": .string("skip_existing"),
                "artifacts": .array([.string("bounce"), .string("preview")]),
                "confirmed": .bool(true),
            ],
            router: router,
            resume: true,
            options: options
        )

        #expect(run.mode == "resume")
        #expect(run.status == "completed")
        #expect(run.artifactsTotal == 2)
        #expect(run.artifactsSkipped == 1)
        #expect(run.artifactsVerified == 1)

        let artifacts = try #require(run.projects.first?.artifacts)
        let bounce = try #require(artifacts.first { $0.kind == "bounce" })
        let preview = try #require(artifacts.first { $0.kind == "preview" })
        // The already-present bounce was skipped (State A, no bounce fired).
        #expect(bounce.state == "A")
        #expect(bounce.verified)
        #expect(!bounce.bounceFired)
        #expect(bounce.reason == "skipped_already_verified")
        // The missing preview was produced (State A, bounce fired).
        #expect(preview.state == "A")
        #expect(preview.verified)
        #expect(preview.bounceFired)
    }

    @Test("identity mismatch fails closed and never bounces the wrong project")
    func identityMismatchFailsClosed() async throws {
        let (projDir, projDirFolder) = try exportFolder()
        defer { projDirFolder.remove() }
        let (outputRoot, outputRootFolder) = try exportFolder()
        defer { outputRootFolder.remove() }
        let project = try makeLogicxProject(in: projDir, named: "Identity Song")
        let bouncePath = plannedArtifactPath(outputRoot: outputRoot, displayName: "Identity Song", kind: "bounce")

        let bounceFired = BoolFlag()
        let router = await makeExportRouter()
        // Front document reports a DIFFERENT project than the one we planned.
        var options = fastOptions(identity: { "/Users/someone/OtherProject.logicx" })
        options.bounce = { request in
            bounceFired.set()
            _ = try? writeToneWav(at: URL(fileURLWithPath: bouncePath))
            return bounceOutcome(request)
        }

        let run = await ProjectExportExecutor.run(
            params: [
                "projects": .array([.string(project.path)]),
                "output_root": .string(outputRoot.path),
                "artifacts": .array([.string("bounce")]),
                "confirmed": .bool(true),
            ],
            router: router,
            resume: false,
            options: options
        )

        #expect(run.status == "failed")
        #expect(run.artifactsFailed == 1)
        #expect(run.artifactsVerified == 0)

        let runProject = try #require(run.projects.first)
        #expect(runProject.opened)
        #expect(!runProject.identityVerified)

        let artifact = try #require(runProject.artifacts.first)
        #expect(artifact.state == "C")
        #expect(!artifact.verified)
        #expect(!artifact.bounceFired)
        let error = try #require(artifact.error)
        #expect(error.contains("project_identity_mismatch"))
        // Critically: no bounce was triggered and no file was written.
        #expect(!bounceFired.isSet)
        #expect(!FileManager.default.fileExists(atPath: bouncePath))
    }

    @Test("missing artifact after bounce gives State B (uncertain), not State A")
    func missingArtifactGivesStateB() async throws {
        let (projDir, projDirFolder) = try exportFolder()
        defer { projDirFolder.remove() }
        let (outputRoot, outputRootFolder) = try exportFolder()
        defer { outputRootFolder.remove() }
        let project = try makeLogicxProject(in: projDir, named: "Missing Song")

        // Bounce SUCCEEDS at the channel level but writes NOTHING — the artifact
        // never appears. Must NOT be reported as verified.
        let router = await makeExportRouter()
        var options = fastOptions(identity: { project.path })
        options.bounce = { request in
                        return bounceOutcome(request)
        }

        let run = await ProjectExportExecutor.run(
            params: [
                "projects": .array([.string(project.path)]),
                "output_root": .string(outputRoot.path),
                "artifacts": .array([.string("bounce")]),
                "confirmed": .bool(true),
            ],
            router: router,
            resume: false,
            options: options
        )

        #expect(run.status == "uncertain") // State B evidence is not a hard failure
        #expect(run.artifactsUncertain == 1)
        #expect(run.artifactsVerified == 0)
        let artifact = try #require(run.projects.first?.artifacts.first)
        #expect(artifact.state == "B")
        #expect(!artifact.verified)
        #expect(artifact.bounceFired)
        #expect(artifact.reason == "result_incomplete: no file was written")
    }

    @Test("silent artifact after bounce gives State B (uncertain), not State A")
    func silentArtifactGivesStateB() async throws {
        let (projDir, projDirFolder) = try exportFolder()
        defer { projDirFolder.remove() }
        let (outputRoot, outputRootFolder) = try exportFolder()
        defer { outputRootFolder.remove() }
        let project = try makeLogicxProject(in: projDir, named: "Silent Song")
        let bouncePath = plannedArtifactPath(outputRoot: outputRoot, displayName: "Silent Song", kind: "bounce")

        // Bounce writes a fully-silent WAV — present + non-zero but analysis fails.
        let router = await makeExportRouter()
        var options = fastOptions(identity: { project.path })
        options.bounce = { request in
            _ = try? writeSilentWav(at: URL(fileURLWithPath: bouncePath))
            return bounceOutcome(request)
        }

        let run = await ProjectExportExecutor.run(
            params: [
                "projects": .array([.string(project.path)]),
                "output_root": .string(outputRoot.path),
                "artifacts": .array([.string("bounce")]),
                "confirmed": .bool(true),
            ],
            router: router,
            resume: false,
            options: options
        )

        #expect(run.artifactsUncertain == 1)
        #expect(run.artifactsVerified == 0)
        let artifact = try #require(run.projects.first?.artifacts.first)
        #expect(artifact.state == "B")
        #expect(!artifact.verified)
        #expect(artifact.bounceFired)
        let reason = try #require(artifact.reason)
        #expect(reason.contains("artifact_unverified"))
        #expect(reason.contains("near_silent_output"))
        let evidence = try #require(artifact.evidence)
        #expect(evidence.silenceRatio >= 0.98)
    }

    private func run(
        _ project: URL, _ outputRoot: URL, _ options: ProjectExportExecutor.Options, resume: Bool = true,
        extra: [String: Value] = [:]
    ) async throws -> ProjectExportRunResult {
        await ProjectExportExecutor.run(
            params: ["project": .string(project.path), "output_root": .string(outputRoot.path), "confirmed": .bool(true)]
                .merging(extra) { $1 },
            router: await makeExportRouter(), resume: resume, options: options
        )
    }

    @Test("the request names project, folder, name and only the settings the caller named")
    func requestCarriesWhatWasAsked() async throws {
        let (projDir, projDirFolder) = try exportFolder()
        defer { projDirFolder.remove() }
        let project = try makeLogicxProject(in: projDir, named: "Asked")
        let (outputRoot, outputRootFolder) = try exportFolder()
        defer { outputRootFolder.remove() }
        let seen = RequestBox()
        var options = fastOptions(identity: { project.path })
        options.bounce = { seen.set($0); return bounceOutcome($0) }
        _ = try await run(project, outputRoot, options, resume: false, extra: ["bit_depth": .int(16), "range": .string("cycle")])
        let request = try #require(seen.value)
        #expect(request.projectPath == project.path)
        #expect(request.finalPath == plannedArtifactPath(outputRoot: outputRoot, displayName: "Asked", kind: "bounce"))
        #expect(request.bitDepth == .b16)
        #expect(request.sampleRate == nil)
        #expect(request.range == .cycle)
        #expect(request.overwrite == .refuse)
    }

    @Test("a project that is open already is not opened again, whichever one is in front")
    func openProjectIsNotOpenedAgain() async throws {
        let (projDir, projDirFolder) = try exportFolder()
        defer { projDirFolder.remove() }
        let project = try makeLogicxProject(in: projDir, named: "Open")
        let opened = BoolFlag()
        let router = await makeExportRouter(openSucceeds: false, openSideEffect: { opened.set() })
        let (outputRoot, outputRootFolder) = try exportFolder()
        defer { outputRootFolder.remove() }
        let result = await ProjectExportExecutor.run(
            params: ["project": .string(project.path), "output_root": .string(outputRoot.path), "confirmed": .bool(true)],
            router: router, resume: false, options: fastOptions(identity: { project.path })
        )
        #expect(!opened.isSet)
        #expect(result.projects.first?.observedProjectPath == project.path)
        #expect(result.artifactsFailed == 0)
    }

    @Test("while Logic exports, or its windows do not read, nothing is opened or started", arguments: [true, nil])
    func nothingStartsDuringAnExport(_ exporting: Bool?) async throws {
        let (projDir, projDirFolder) = try exportFolder()
        defer { projDirFolder.remove() }
        let project = try makeLogicxProject(in: projDir, named: "Busy")
        let bounced = BoolFlag()
        var options = fastOptions(identity: { project.path })
        options.isExporting = { exporting }
        options.bounce = { bounced.set(); return bounceOutcome($0) }
        let (outputRoot, outputRootFolder) = try exportFolder()
        defer { outputRootFolder.remove() }
        let result = try await run(project, outputRoot, options)
        #expect(!bounced.isSet)
        let first = try #require(result.projects.first)
        #expect(!first.opened)
        #expect(first.artifacts.first?.state == "B")
        #expect(result.status == "uncertain")
        #expect(!result.safeToRetry)
    }

    @Test("resume does not take a file from before the project was last saved, nor one with other settings")
    func existingFileFromAnotherVersion() async throws {
        let (projDir, projDirFolder) = try exportFolder()
        defer { projDirFolder.remove() }
        let project = try makeLogicxProject(in: projDir, named: "Older")
        let (outputRoot, outputRootFolder) = try exportFolder()
        defer { outputRootFolder.remove() }
        let path = plannedArtifactPath(outputRoot: outputRoot, displayName: "Older", kind: "bounce")
        ExportPanelLogicModel.writePCM(path, seconds: 1, rate: 48_000, bits: 24)
        let bounced = BoolFlag()
        var options = fastOptions(identity: { project.path })
        options.bounce = { bounced.set(); return bounceOutcome($0) }
        let skip: [String: Value] = ["collision_policy": .string("skip_existing")]
        #expect(try await run(project, outputRoot, options, extra: skip).artifactsSkipped == 1)

        let other = try await run(project, outputRoot, options, extra: skip.merging(["bit_depth": .int(16)]) { $1 })
        let differs = try #require(other.projects.first?.artifacts.first?.reason)
        #expect(differs.hasPrefix("existing_artifact_differs"))

        let data = project.appendingPathComponent("Alternatives/000")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try Data([1]).write(to: data.appendingPathComponent("ProjectData"))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)],
                                              ofItemAtPath: data.appendingPathComponent("ProjectData").path)
        let older = try await run(project, outputRoot, options, extra: skip)
        let old = try #require(older.projects.first?.artifacts.first?.reason)
        #expect(old.hasPrefix("existing_artifact_older_than_project"))
        #expect(older.artifactsUncertain == 1)
        #expect(!bounced.isSet)
    }

    @Test("a refused bounce is State C with nothing sent; an unproved one is State B with its folder")
    func outcomesKeepTheirState() async throws {
        let (projDir, projDirFolder) = try exportFolder()
        defer { projDirFolder.remove() }
        let project = try makeLogicxProject(in: projDir, named: "States")
        var options = fastOptions(identity: { project.path })
        options.bounce = { .init(state: .refused, stage: "folder_not_proved", hint: "No.", path: $0.finalPath) }
        let (outputRoot, outputRootFolder) = try exportFolder()
        defer { outputRootFolder.remove() }
        let refused = try #require(try await run(project, outputRoot, options).projects.first?.artifacts.first)
        #expect(refused.state == "C")
        #expect(refused.error == "folder_not_proved: No.")
        #expect(!refused.writeAttempted)
        options.bounce = { .init(state: .uncertain, stage: "timed_out", hint: "Later.", fired: true, path: $0.finalPath, unfinished: "/x") }
        let (openRoot, openRootFolder) = try exportFolder()
        defer { openRootFolder.remove() }
        let open = try #require(try await run(project, openRoot, options).projects.first?.artifacts.first)
        #expect(open.state == "B")
        #expect(open.writeAttempted)
        #expect(open.unfinished == "/x")
    }
}

private final class RequestBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ProjectBounce.Request?
    var value: ProjectBounce.Request? { lock.withLock { stored } }
    func set(_ request: ProjectBounce.Request) { lock.withLock { stored = request } }
}
