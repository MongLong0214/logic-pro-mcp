import Foundation

extension ProjectExportExecutor {
    static func overwriteBlockedArtifact(
        _ artifact: ProjectExportPlanArtifact,
        plan: ProjectExportPlan,
        options: Options
    ) -> RunArtifact? {
        guard plan.collisionPolicy == "fail_if_exists" else { return nil }
        if artifact.filenamesLateBound == true {
            let existingAudio = ProjectExportArtifactPathPolicy.supportedAudioEntries(
                in: artifact.destination ?? artifact.path,
                fileManager: options.fileManager
            )
            switch existingAudio {
            case .unreadable(let reason):
                return failedArtifact(
                    artifact,
                    error: "overwrite_check_unavailable: collision_policy=fail_if_exists requires a readable late-bound stem destination: \(reason)"
                )
            case .files(let files) where !files.isEmpty:
                return failedArtifact(
                    artifact,
                    error: "overwrite_blocked: collision_policy=fail_if_exists and the late-bound stem destination contains \(files.count) suffix-qualified top-level audio entry/entries"
                )
            case .files:
                break
            }
            return artifact.verification.wouldOverwrite
                ? failedArtifact(
                    artifact,
                    error: "overwrite_blocked: collision_policy=fail_if_exists and the late-bound stem destination already contained audio at plan time"
                )
                : nil
        }
        switch ProjectExportArtifactPathPolicy.preferredExistingVariant(
            for: artifact.path,
            fileManager: options.fileManager
        ) {
        case .found(let blockingPath):
            return failedArtifact(
                artifact,
                error: "overwrite_blocked: collision_policy=\(plan.collisionPolicy) and artifact already exists at \(blockingPath)"
            )
        case .unreadable(let reason):
            return failedArtifact(
                artifact,
                error: "overwrite_check_unavailable: collision_policy=\(plan.collisionPolicy) requires a readable destination: \(reason)"
            )
        case .absent:
            break
        }
        if artifact.verification.wouldOverwrite {
            return failedArtifact(
                artifact,
                error: "overwrite_blocked: collision_policy=\(plan.collisionPolicy) and artifact already exists"
            )
        }
        return nil
    }

    static func preflightArtifactOutcome(
        _ artifact: ProjectExportPlanArtifact,
        project: ProjectExportPlanProject,
        plan: ProjectExportPlan,
        options: Options
    ) -> RunArtifact? {
        if let overwriteBlocked = overwriteBlockedArtifact(artifact, plan: plan, options: options) {
            return overwriteBlocked
        }
        if artifact.filenamesLateBound == true {
            guard artifact.verification.issues.isEmpty else {
                return failedArtifact(
                    artifact,
                    error: artifact.planningReason ?? "late_bound_stem_blocked: \(artifact.verification.issues.joined(separator: ","))"
                )
            }
            return nil
        }
        if artifact.verification.exists {
            guard artifact.verification.issues.isEmpty else {
                return failedArtifact(
                    artifact,
                    error: "artifact_blocked: \(artifact.verification.issues.joined(separator: ","))"
                )
            }
            return skippedArtifact(artifact, project: project, plan: plan, options: options)
        }
        guard artifact.verification.issues.isEmpty else {
            return failedArtifact(
                artifact,
                error: "artifact_blocked: \(artifact.verification.issues.joined(separator: ","))"
            )
        }
        return nil
    }

    static func produceArtifacts(
        artifact: ProjectExportPlanArtifact,
        project: ProjectExportPlanProject,
        plan: ProjectExportPlan,
        options: Options
    ) async -> [RunArtifact] {
        if let blocked = overwriteBlockedArtifact(artifact, plan: plan, options: options) {
            return subjectScopedArtifacts(blocked, for: artifact)
        }
        if artifact.filenamesLateBound == true {
            return await produceStems(artifact: artifact, project: project, plan: plan, options: options)
        }
        return [await produceBounce(artifact: artifact, project: project, plan: plan, options: options)]
    }

    private static func produceBounce(
        artifact: ProjectExportPlanArtifact,
        project: ProjectExportPlanProject,
        plan: ProjectExportPlan,
        options: Options
    ) async -> RunArtifact {
        let target = URL(fileURLWithPath: artifact.path), folder = target.deletingLastPathComponent().path
        do {
            try options.fileManager.createDirectory(atPath: folder, withIntermediateDirectories: true)
        } catch {
            return failedArtifact(artifact, error: "output_folder_unavailable: \(error.localizedDescription)")
        }
        guard OperationTraceContext.claimDeadlineEffect("project_export_bounce") else {
            return failedArtifact(artifact, error: "deadline_won_before_bounce")
        }
        let outcome = await options.bounce(ProjectBounce.Request(
            projectPath: project.projectPath, outputDir: folder,
            filename: target.deletingPathExtension().lastPathComponent, fileType: .wav,
            bitDepth: plan.settings.bitDepth, sampleRate: plan.settings.sampleRate, range: plan.settings.range,
            overwrite: .refuse, timeoutSeconds: ProjectBounce.defaultTimeoutSeconds
        ))
        func result(_ state: String, error: String? = nil, reason: String? = nil, evidence: ArtifactEvidence? = nil) -> RunArtifact {
            RunArtifact(
                kind: artifact.kind, path: outcome.path, state: state, verified: state == "A", bounceFired: outcome.fired,
                writeAttempted: outcome.fired, error: error, reason: reason, evidence: evidence, settings: outcome.settings,
                format: outcome.header, recovered: outcome.recovered, unfinished: outcome.unfinished
            )
        }
        let why = [outcome.stage, outcome.hint].compactMap { $0 }.joined(separator: ": ")
        if outcome.state == .refused { return result("C", error: why) }
        guard outcome.header != nil else { return result("B", reason: why) }

        let analysis = options.analyze(outcome.path, analysisPolicy(plan: plan, options: options))
        if analysis.verification.reasons.contains("unsafe_path") {
            return result("C", error: "artifact_path_unsafe: \(analysis.verification.detail ?? analysis.verification.reasons.joined(separator: ","))")
        }
        let evidence = ArtifactEvidence(from: analysis, source: "audio_analyzer")
        if outcome.state == .uncertain { return result("B", reason: why, evidence: evidence) }
        guard analysis.verification.status == .pass else {
            return result("B", reason: "artifact_unverified: \(analysis.verification.reasons.joined(separator: ","))", evidence: evidence)
        }
        let remarks = [outcome.recovered ? "made_by_an_earlier_call" : nil, outcome.cycle?.note].compactMap { $0 }
        return result("A", reason: remarks.isEmpty ? nil : remarks.joined(separator: ". "), evidence: evidence)
    }

    private static func produceStems(
        artifact: ProjectExportPlanArtifact,
        project: ProjectExportPlanProject,
        plan: ProjectExportPlan,
        options: Options
    ) async -> [RunArtifact] {
        let destination = artifact.destination ?? artifact.path
        guard let subjects = artifact.subjects, !subjects.isEmpty else {
            return [failedArtifact(
                artifact,
                error: "stem_subject_list_unavailable_at_execution: refusing export without populated-track subjects"
            )]
        }
        guard OperationTraceContext.claimDeadlineEffect("project_export_stem") else {
            return subjectScopedArtifacts(failedArtifact(artifact, error: "deadline_won_before_stem_export"), for: artifact)
        }
        let outcome = await options.stems(project.projectPath, destination, subjects.count)
        let why = [outcome.stage, outcome.hint].compactMap { $0 }.joined(separator: ": ")
        let observations = outcome.files.map { stemOutputObservation(path: $0, plan: plan, options: options) }
        return subjects.map { subject in
            RunArtifact(
                kind: artifact.kind, path: outcome.folder ?? destination, state: outcome.state == .refused ? "C" : "B", verified: false,
                bounceFired: outcome.fired, writeAttempted: outcome.fired, error: outcome.state == .refused ? why : nil,
                reason: outcome.state == .verified
                    ? "stem_subject_file_binding_unestablished: \(observations.count) files for \(subjects.count) tracks" : outcome.state == .uncertain ? why : nil,
                evidence: nil, subject: subject, observedStemOutputs: observations.isEmpty ? nil : observations,
                settings: outcome.settings, unfinished: outcome.unfinished
            )
        }
    }

    private static func stemOutputObservation(
        path: String,
        plan: ProjectExportPlan,
        options: Options
    ) -> ProjectExportObservedStemOutput {
        let analysis = options.analyze(path, analysisPolicy(plan: plan, options: options))
        let evidence = ArtifactEvidence(from: analysis, source: "audio_analyzer")
        if analysis.verification.reasons.contains("unsafe_path") {
            return ProjectExportObservedStemOutput(
                path: path,
                verified: false,
                reason: "artifact_path_unsafe: \(analysis.verification.detail ?? analysis.verification.reasons.joined(separator: ","))",
                evidence: evidence
            )
        }
        if analysis.verification.status == .pass {
            return ProjectExportObservedStemOutput(
                path: path,
                verified: true,
                reason: nil,
                evidence: evidence
            )
        }
        return ProjectExportObservedStemOutput(
            path: path,
            verified: false,
            reason: "artifact_unverified: \(analysis.verification.reasons.joined(separator: ","))",
            evidence: evidence
        )
    }

    /// A late-bound stem has one result per requested subject even when it
    /// refuses before the panel opens.  An unscoped preflight result would
    /// otherwise change result cardinality merely because it ran early.
    static func subjectScopedArtifacts(
        _ result: RunArtifact,
        for artifact: ProjectExportPlanArtifact
    ) -> [RunArtifact] {
        guard artifact.filenamesLateBound == true,
              let subjects = artifact.subjects,
              !subjects.isEmpty else {
            return [result]
        }
        return subjects.map { subject in
            RunArtifact(
                kind: result.kind,
                path: result.path,
                state: result.state,
                verified: result.verified,
                bounceFired: result.bounceFired,
                writeAttempted: result.writeAttempted,
                error: result.error,
                reason: result.reason,
                evidence: result.evidence,
                subject: subject,
                observedStemOutputs: result.observedStemOutputs
            )
        }
    }

    static func analysisPolicy(plan: ProjectExportPlan, options: Options) -> AudioAnalyzer.AnalysisPolicy {
        var policy = AudioAnalyzer.AnalysisPolicy.default
        policy.outputRoot = plan.outputRoot
        policy.minimumDurationSeconds = options.minimumDurationSeconds
        policy.minimumFileSizeBytes = 1
        return policy
    }

    static func skippedArtifact(
        _ artifact: ProjectExportPlanArtifact,
        project: ProjectExportPlanProject,
        plan: ProjectExportPlan,
        options: Options
    ) -> RunArtifact {
        guard artifact.verification.exists,
              artifact.verification.issues.isEmpty else {
            return RunArtifact(
                kind: artifact.kind,
                path: artifact.path,
                state: "C",
                verified: false,
                bounceFired: false,
                writeAttempted: false,
                error: "skip_precondition_failed",
                reason: nil,
                evidence: nil
            )
        }
        let existingPath: String
        switch ProjectExportArtifactPathPolicy.preferredExistingVariant(
            for: artifact.path,
            fileManager: options.fileManager
        ) {
        case .found(let path):
            existingPath = path
        case .absent:
            return RunArtifact(
                kind: artifact.kind,
                path: artifact.path,
                state: "C",
                verified: false,
                bounceFired: false,
                writeAttempted: false,
                error: "skip_precondition_failed",
                reason: nil,
                evidence: nil
            )
        case .unreadable(let reason):
            return RunArtifact(
                kind: artifact.kind,
                path: artifact.path,
                state: "C",
                verified: false,
                bounceFired: false,
                writeAttempted: false,
                error: "skip_precondition_unavailable: \(reason)",
                reason: nil,
                evidence: nil
            )
        }
        let analysis = options.analyze(existingPath, analysisPolicy(plan: plan, options: options))
        if analysis.verification.reasons.contains("unsafe_path") {
            return RunArtifact(
                kind: artifact.kind,
                path: existingPath,
                state: "C",
                verified: false,
                bounceFired: false,
                writeAttempted: false,
                error: "existing_artifact_path_unsafe: \(analysis.verification.detail ?? analysis.verification.reasons.joined(separator: ","))",
                reason: nil,
                evidence: nil
            )
        }
        let evidence = ArtifactEvidence(from: analysis, source: "skip_reverify")
        let header = try? PCMFileHeader.read(path: existingPath).get()
        if let doubt = existingArtifactDoubt(existingPath, header, project: project, plan: plan) {
            return RunArtifact(
                kind: artifact.kind, path: existingPath, state: "B", verified: false, bounceFired: false, writeAttempted: false,
                error: nil, reason: doubt, evidence: evidence, format: header
            )
        }
        guard analysis.verification.status == .pass else {
            return RunArtifact(
                kind: artifact.kind,
                path: existingPath,
                state: "B",
                verified: false,
                bounceFired: false,
                writeAttempted: false,
                error: nil,
                reason: "existing_artifact_unverified: \(analysis.verification.reasons.joined(separator: ","))",
                evidence: evidence
            )
        }
        return RunArtifact(
            kind: artifact.kind,
            path: existingPath,
            state: "A",
            verified: true,
            bounceFired: false,
            writeAttempted: false,
            error: nil,
            reason: "skipped_already_verified",
            evidence: evidence,
            format: header
        )
    }

    /// Why an existing file may not be the result that is asked for. It is neither exported again nor replaced.
    private static func existingArtifactDoubt(
        _ path: String, _ header: PCMFileHeader?, project: ProjectExportPlanProject, plan: ProjectExportPlan
    ) -> String? {
        let asked = BounceSettings(bitDepth: plan.settings.bitDepth?.rawValue, sampleRate: plan.settings.sampleRate)
        if let difference = header.flatMap(asked.mismatch) { return "existing_artifact_differs: it has \(difference)" }
        let saved = ExportStaging.ProjectState.read(project.projectPath, unsaved: nil).files.values.map { $0[1] }.max()
        if let saved, let made = ExportStaging.identity(path)?[3], saved > made {
            return "existing_artifact_older_than_project: the project was saved after this file was made"
        }
        return nil
    }

    static func failedArtifact(
        _ artifact: ProjectExportPlanArtifact,
        error: String
    ) -> RunArtifact {
        RunArtifact(
            kind: artifact.kind,
            path: artifact.path,
            state: "C",
            verified: false,
            bounceFired: false,
            writeAttempted: false,
            error: error,
            reason: nil,
            evidence: nil
        )
    }
}
