@preconcurrency import ApplicationServices
import Darwin
import Dispatch
import Foundation

protocol ServerStarting: Sendable {
    func start() async throws
    func closeStartup()
    func stop() async
    /// The mutating operation still under way, if any. Read by the client-disconnect shutdown.
    func inFlightMutation() -> String?
}

extension ServerStarting {
    /// Default no-op so existing test mocks that only implement `start()` keep
    /// working. Production `LogicProServer` overrides with the real teardown.
    func closeStartup() {}
    func stop() async {}
    func inFlightMutation() -> String? { nil }
}

extension LogicProServer: ServerStarting {
    nonisolated func closeStartup() { startupReadiness.close() }
}

enum MainEntrypoint {
    private struct LifecycleTerminalReceipt: Encodable {
        let schema = "logic_pro_mcp_lifecycle_terminal.v1"
        let command: String
        let state = "C"
        let success = false
        let terminal = true
        let reason = "live_lifecycle_unavailable"
        let writeAttempted = false
        let humanInterventionRequired = false
        let humanInterventionRequests = 0
        let humanDependentTransitions = 0

        enum CodingKeys: String, CodingKey {
            case schema
            case command
            case state
            case success
            case terminal
            case reason
            case writeAttempted = "write_attempted"
            case humanInterventionRequired = "human_intervention_required"
            case humanInterventionRequests = "human_intervention_requests"
            case humanDependentTransitions = "human_dependent_transitions"
        }
    }

    static func eventListProbeCells(_ row: RawEventRow) -> [String: Any] {
        row.reduce(into: [String: Any]()) { out, pair in
            var cell: [String: Any] = [
                "sliderValue": pair.value.sliderValue as Any,
                "valueDescription": pair.value.valueDescription as Any,
            ]
            if let groupSliderValues = pair.value.reportedGroupValues {
                cell["groupSliderValues"] = groupSliderValues
            }
            out[pair.key.id] = cell
        }
    }

    static func run(
        arguments: [String],
        permissionCheck: (() -> PermissionChecker.PermissionStatus)? = nil,
        serverFactory: () -> any ServerStarting = { LogicProServer() },
        approvalStoreFactory: () -> any ManualValidationStoring = { ManualValidationStore() },
        doctorRuntime: SetupDoctor.Runtime = .production,
        lifecycleRuntime: SetupLifecycle.Runtime = .production,
        // Injected so doctor's color/TTY gating is pinnable in tests (AC-5.4).
        isStdoutTTY: () -> Bool = { isatty(STDOUT_FILENO) != 0 },
        doctorEnvironment: [String: String] = ProcessInfo.processInfo.environment,
        // #284: injected so the qualification entry point is drivable in tests without spawning a
        // real run. Restored 2026-09-14 with the rest of the subsystem.
        qualificationCommand: ([String]) async -> QualificationCommandResult = { arguments in
            await QualificationRunner().run(arguments: arguments)
        },
        writeStdout: (String) -> Void = { message in
            FileHandle.standardOutput.write(Data(message.utf8))
        },
        writeStderr: (String) -> Void = { message in
            FileHandle.standardError.write(Data(message.utf8))
        }
    ) async -> Int {
        // `--version` and `--help` are terminal global flags: print and exit
        // WITHOUT creating the approval store, checking permissions, or —
        // critically — starting the long-lived MCP server channels (#212/#213).
        // Placed before every other branch so no side effect runs first.
        //
        // `--version` emits the bare version string only: SetupLifecycle
        // .productionInstalledBinaryVersion() runs the installed binary with
        // `--version`, requires exit 0, and compares the trimmed stdout for
        // EQUALITY against ServerConfig.serverVersion to detect install drift.
        // Any prefix (e.g. "logic-pro-mcp 3.7.4") would break that equality.
        if hasFlag("--version", or: "-V", in: arguments) {
            writeStdout(ServerConfig.serverVersion + "\n")
            return 0
        }
        if hasFlag("--help", or: "-h", in: arguments) {
            writeStdout(usageText + "\n")
            return 0
        }

        // #284: `--qualify` runs the live qualification against this exact binary. It writes its
        // own stdout/stderr and returns its own exit code, so it short-circuits here before any
        // server or doctor routing.
        if let command = arguments.dropFirst().first,
           command == "--qualify" {
            let result = await qualificationCommand(arguments)
            if !result.stdout.isEmpty { writeStdout(result.stdout) }
            if !result.stderr.isEmpty { writeStderr(result.stderr) }
            return result.exitCode
        }

        let approvalStore = approvalStoreFactory()

        if isDoctorCommand(arguments) {
            // Arm the opt-in update lookup ONLY when --check-updates is present, so
            // the default run never touches the network (G7/NG4). A test-injected
            // lookup (already non-nil) is left untouched.
            var runtime = doctorRuntime
            if arguments.contains("--check-updates"), runtime.latestReleaseLookup == nil {
                runtime.latestReleaseLookup = { SetupDoctor.productionLatestReleaseLookup() }
            }
            let report: SetupDoctor.Report
            if runtime.collectSnapshot && permissionCheck == nil {
                report = await SetupDoctor.runDoctor(arguments: arguments, runtime: runtime, store: approvalStore)
            } else {
                report = SetupDoctor.generate(
                    arguments: arguments, permissionStatus: permissionCheck?() ?? PermissionChecker.check(),
                    approvals: await approvalStore.list(), runtime: runtime, manualStoreHealth: await approvalStore.health()
                )
            }
            if arguments.contains("--json") {
                // --json is the machine contract: identical bytes regardless of
                // verbosity/color flags (AC-5.5).
                writeStdout(encodeJSON(report) + "\n")
            } else if arguments.contains("--report") {
                writeStdout((report.snapshot?.markdown ?? SetupDoctor.renderHuman(report)) + "\n")
            } else {
                let mode: SetupDoctor.OutputMode = arguments.contains("--verbose")
                    ? .verbose
                    : (arguments.contains("--quiet") ? .quiet : .default)
                let useColor = isStdoutTTY() && doctorEnvironment["NO_COLOR"] == nil
                writeStdout(SetupDoctor.renderHuman(report, mode: mode, useColor: useColor) + "\n")
            }
            return arguments.contains("--strict")
                ? SetupDoctor.strictExitCode(report)
                : (SetupDoctor.shouldExitWithFailure(report) ? 1 : 0)
        }

        if isLifecycleSubcommand(arguments) {
            // #214: `LogicProMCP lifecycle <install|update|uninstall> [--json]`
            // is the documented read-only planning surface. Pre-fix the
            // `lifecycle` verb was unparsed and fell through to server startup
            // (the audit saw a hang/timeout). It prints the SAME plan the bare
            // `<action> --dry-run` form produces — no `--dry-run` needed because
            // the `lifecycle` namespace never executes anything; live execution
            // stays delegated to Scripts/install.sh / uninstall.sh.
            guard let command = lifecycleSubcommandAction(arguments) else {
                let valid = SetupLifecycle.Command.allCases.map(\.rawValue).joined(separator: "|")
                writeStderr(
                    "Usage: LogicProMCP lifecycle <\(valid)> [--json]\n"
                        + "Prints a read-only lifecycle plan (see docs/SETUP.md).\n"
                )
                return 1
            }
            let plan = SetupLifecycle.plan(command: command, runtime: lifecycleRuntime)
            let output = arguments.contains("--json")
                ? encodeJSON(plan)
                : SetupLifecycle.renderHuman(plan)
            writeStdout(output + "\n")
            return 0
        }

        if let command = lifecycleCommand(arguments) {
            // Live execution is intentionally NOT performed here — it is delegated
            // to the separately invoked installer/uninstaller. Without --dry-run
            // this entrypoint terminates rather than asking a person to continue
            // through another command.
            guard arguments.contains("--dry-run") else {
                let receipt = LifecycleTerminalReceipt(command: command.rawValue)
                if arguments.contains("--json") {
                    writeStderr(encodeJSON(receipt, compact: true) + "\n")
                } else {
                    writeStderr(
                        "Lifecycle \(command.rawValue) terminal outcome: live execution is "
                            + "unavailable in this binary; write attempted: false; "
                            + "human-dependent transitions: 0; human-intervention requests: 0.\n"
                    )
                }
                return 1
            }
            let plan = SetupLifecycle.plan(command: command, runtime: lifecycleRuntime)
            let output = arguments.contains("--json")
                ? encodeJSON(plan)
                : SetupLifecycle.renderHuman(plan)
            writeStdout(output + "\n")
            return 0
        }

        if arguments.contains("--list-approvals") {
            let approvals = await approvalStore.list()
            writeStderr(ManualValidationStore.summary(for: approvals) + "\n")
            return 0
        }

        if let rawChannel = optionValue("--approve-channel", in: arguments) {
            guard let channel = ManualValidationChannel.parse(rawChannel) else {
                writeStderr("Unknown approval channel: \(rawChannel)\n")
                return 1
            }
            do {
                try await approvalStore.approve(channel, note: optionValue("--approval-note", in: arguments))
                writeStderr(
                    "Recorded legacy \(channel.rawValue) compatibility assertion; "
                        + "this does not qualify unattended execution.\n"
                )
                return 0
            } catch {
                writeStderr("Failed to persist approval for \(channel.rawValue): \(error)\n")
                return 1
            }
        }

        if let rawChannel = optionValue("--skip-channel", in: arguments) {
            guard let channel = ManualValidationChannel.parse(rawChannel) else {
                writeStderr("Unknown manual-validation channel: \(rawChannel)\n")
                return 1
            }
            do {
                try await approvalStore.skip(channel, note: optionValue("--skip-note", in: arguments))
                writeStderr(
                    "Recorded legacy \(channel.rawValue) compatibility skip; "
                        + "this does not qualify unattended execution.\n"
                )
                return 0
            } catch {
                writeStderr("Failed to persist skip decision for \(channel.rawValue): \(error)\n")
                return 1
            }
        }

        if let rawChannel = optionValue("--revoke-channel", in: arguments) {
            guard let channel = ManualValidationChannel.parse(rawChannel) else {
                writeStderr("Unknown approval channel: \(rawChannel)\n")
                return 1
            }
            do {
                try await approvalStore.revoke(channel)
                writeStderr("Removed legacy compatibility record for \(channel.rawValue).\n")
                return 0
            } catch {
                writeStderr("Failed to revoke approval for \(channel.rawValue): \(error)\n")
                return 1
            }
        }

        // #616: a release-constructible probe of the Event List note table.
        //
        // The ship gate binds live evidence to sha256 of THIS binary. `EventListReadbackCollector`
        // lives in it, but `collect` needs a `RegistryResolvedIdentityProof` whose only mint is
        // compiled under a debug condition — so the shipped artifact contained the code under test
        // and could not enter it, and every live check written about that code scored zero mutations.
        //
        // This flag is observation only. It mints no identity, calls no `assessReadback`, completes
        // no qualification, and adds no MCP surface: the dark provider stays dark and
        // `publicProvider()` stays nil. What it does is run the same `readHeaders`/`readRows`/`readRow`
        // path the collector runs, against live Logic, from the artifact the gate hashes — so a
        // harness can watch that path change when the product changes, which is what the gate has
        // always asked for and what no route I tried before could give it.
        // The sibling of `--probe-event-list`, for the one question that flag cannot answer.
        //
        // That flag is strict: it throws on the first row it cannot read, which is right for a
        // manifest and useless for measuring where the readable window ENDS. A forty-note region
        // throws at row 32 and says nothing about rows 33 onward, so whether the table can be
        // harvested by scrolling and stitching — the `contiguous harvest` question this readback is
        // blocked on — could not be measured at all.
        //
        // Same footing as its sibling: observation only, no identity mint, no assessment, no MCP
        // surface, `publicProvider()` still nil.
        if arguments.contains("--probe-event-list-window") {
            do {
                let seen = try EventListReadbackCollector.observeVisibleWindow()
                let payload: [String: Any] = [
                    "ok": true,
                    "total_rows": seen.totalRows,
                    "readable_rows": seen.readable.count,
                    "readable_indices": seen.readable,
                    "unreadable": seen.unreadable.reduce(into: [String: String]()) { out, pair in
                        out["\(pair.key)"] = pair.value
                    },
                    "live_columns": seen.liveHeaderTitles,
                    "rows": seen.readable.reduce(into: [String: Any]()) { out, index in
                        if let row = seen.rows[index] { out["\(index)"] = eventListProbeCells(row) }
                    },
                ]
                let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
                writeStdout(String(data: data, encoding: .utf8)! + "\n")
                return 0
            } catch {
                let data = try? JSONSerialization.data(
                    withJSONObject: ["ok": false, "error": "\(error)"], options: [.sortedKeys]
                )
                writeStdout((String(data: data ?? Data(), encoding: .utf8) ?? "{\"ok\":false}") + "\n")
                return 1
            }
        }

        if arguments.contains("--probe-event-list") {
            do {
                let seen = try EventListReadbackCollector.observeNoteTable()
                let payload: [String: Any] = [
                    "ok": true,
                    "rows": seen.rows.count,
                    // What LOGIC rendered. `columns` used to be the row keys, which are minted from
                    // the canonical constants on every success — a harness comparing those to the
                    // same constants was comparing English to English and could not fail.
                    "live_columns": seen.liveHeaderTitles,
                    "first_row_cell_children": seen.firstRowCellChildren,
                    "item_count_text": seen.rawItemCountText,
                    "region_path": seen.rawRegionPath,
                    "all_rows": seen.rows.map(eventListProbeCells),
                ]
                let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
                writeStdout(String(data: data, encoding: .utf8)! + "\n")
                return 0
            } catch {
                // The failure is the interesting half: `cellChildCountMismatch(row:column:actual:)` is
                // what the guard under test throws, and a harness has to be able to read it.
                let data = try? JSONSerialization.data(
                    withJSONObject: ["ok": false, "error": "\(error)"], options: [.sortedKeys]
                )
                let text = String(data: data ?? Data(), encoding: .utf8) ?? "{\"ok\":false}"
                writeStdout(text + "\n")
                return 1
            }
        }

        // #628: the counting locator, run against live Logic from the artifact the gate hashes.
        //
        // `AXHelpers.censusDescendant` answers "how many matched", which is the fact the blind
        // `findDescendant` cannot report. A unit test can prove the counting rule against a tree it
        // built itself; only this can show the rule surviving contact with Logic's real one, and
        // the count it returns is checkable against an instrument that is not this code.
        //
        // Observation only, exactly like `--probe-event-list`: it reads, adds no MCP surface, and
        // performs no action. `role` is the one criterion an outside instrument can reproduce
        // without sharing this code's notion of a label, which is what makes the comparison worth
        // making — matching on a LabelSet would have the harness and the product agreeing because
        // they read the same table.
        if arguments.contains("--probe-locator-census") {
            let role = arguments.drop(while: { $0 != "--probe-locator-census" })
                .dropFirst().first ?? "AXButton"
            let depth = Int(arguments.drop(while: { $0 != "--probe-locator-depth" })
                .dropFirst().first ?? "") ?? 10
            guard let window = AXLogicProElements.mainWindow() else {
                writeStdout("{\"ok\":false,\"error\":\"no main window\"}\n")
                return 1
            }
            // `--probe-locator-from <AXDescription>` searches from a named container instead of the
            // window. Without it the probe can only answer "how many X in the whole window", and no
            // call site searches the whole window — they search from a rail, a strip, a header. A
            // count taken from the wrong root is a number about a different question, and the tail
            // of this issue is exactly the work of deciding call site by call site whether the set
            // has one member.
            //
            // The container itself is resolved by the SAME counting rule, so an ambiguous container
            // refuses rather than picking one and reporting a confident count taken from whichever
            // it happened to reach.
            var root = window
            var rootDescription: String? = nil
            var rootCandidates: Int? = nil
            if let from = arguments.drop(while: { $0 != "--probe-locator-from" }).dropFirst().first {
                let container = AXLocalePolicy.censusDescendant(
                    of: window,
                    role: "AXGroup",
                    matching: AXLocalePolicy.LabelSet(
                        canonical: from, variants: [],
                        rationale: "probe argument, matched verbatim"),
                    mode: .exactStrict,
                    maxDepth: depth,
                    outsideContentTables: true, runtime: .production
                )
                rootCandidates = container.candidates
                guard let found = container.element else {
                    let why = container.candidates == 0
                        ? "no container with that description"
                        : "the container description is ambiguous"
                    // #628: the count refuses, the NAMES make the refusal actionable. "2 matched"
                    // cannot distinguish a genuinely ambiguous tree from a selector one word too
                    // broad; the two descriptions can.
                    let named = container.names(runtime: .production)
                    let namesJSON = (try? JSONSerialization.data(withJSONObject: named))
                        .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
                    writeStdout("{\"ok\":false,\"error\":\"\(why)\",\"from\":\"\(from)\","
                        + "\"containerCandidates\":\(container.candidates),"
                        + "\"containerCandidateNames\":\(namesJSON)}\n")
                    return 1
                }
                root = found
                rootDescription = from
            }
            let census = AXHelpers.censusDescendant(of: root, role: role, maxDepth: depth)
            let payload: [String: Any] = [
                "ok": true,
                "role": role,
                "maxDepth": depth,
                "from": rootDescription as Any,
                "containerCandidates": rootCandidates as Any,
                "candidates": census.candidates,
                // Named only when the answer is ambiguous: at one match the name adds nothing the
                // caller did not already ask for, and each name costs an AX round trip.
                "candidateNames": census.candidates > 1 ? census.names(runtime: .production) : [],
                // `identified` is the whole point of the count: it is true only at exactly one, and
                // a reader can tell that from "something was returned" — which the blind lookup
                // reports identically at one match and at nine.
                "identified": census.isUnambiguous,
                "returnedElement": census.element != nil,
            ]
            let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            guard let data, let text = String(data: data, encoding: .utf8) else {
                writeStdout("{\"ok\":false,\"error\":\"could not encode the census\"}\n")
                return 1
            }
            writeStdout(text + "\n")
            return 0
        }

        // #628: the survivor count of a real call site's own predicate.
        //
        // `--probe-locator-census` answers "how many carry this role". It cannot answer the question
        // the tail actually asks, which is how many survive the DISCRIMINATOR a site applies —
        // `isTrackHeadersGroup`, `looksLikeTransportContainer`. Those are the sites this issue is
        // about: they gather many and select one with a predicate, and nothing records whether the
        // predicate left one or several.
        //
        // The predicates are called HERE rather than reimplemented. A measurement that rewrites the
        // rule can disagree with the code for a reason that has nothing to do with the tree, which
        // is the failure this whole issue is a census of.
        //
        // Observation only: it gathers, filters, counts, and returns. It selects nothing.
        // ADR-007's atlas capture. Developer-only, read-only, and redacted BY CONSTRUCTION — see
        // `AXSnapshot`, which is an allowlist rather than a scrubber, so a track or plugin name
        // cannot reach the file by being something the redactor had not heard of.
        //
        //   LogicProMCP --ax-snapshot --ax-snapshot-scope mixer --ax-snapshot-locale ko
        //
        // Writes the document to stdout. The caller decides where it lands, because a command that
        // also chooses the path is a command that can overwrite a fixture nobody meant to replace.
        // The live half of the ADR-007 diff, on its own, so it can be exercised without a whole
        // qualification run. The DECISION is pure and tested offline; this is the part that needs
        // Logic on screen, and a wiring nobody can run separately is a wiring nobody can debug.
        //
        // Reads `LOGIC_MCP_ATLAS_BASELINES` exactly as the qualification path does — same function,
        // not a copy — so a green answer here is about the code that will run there.
        if arguments.contains("--probe-atlas-diff") {
            let captured = AtlasCapture.pairsForThisRun()
            let outcome = AtlasQualification.outcome(
                armed: true, pairs: captured.pairs, dropped: captured.dropped)
            var payload: [String: Any] = ["pairs": captured.pairs.count,
                                          "dropped": captured.dropped,
                                          "scopes": captured.pairs.map(\.scope)]
            switch outcome {
            case .notArmed:
                payload["outcome"] = "not_armed"
            case let .noBaselines(reason):
                payload["outcome"] = "no_baselines"
                payload["reason"] = reason
            case let .diffed(verdict, drifts, unmeasured, _):
                payload["outcome"] = "diffed"
                payload["verdict"] = "\(verdict)"
                payload["moved"] = drifts.filter { $0.status != .stable }
                    .map { "\($0.selectorID)=\($0.status)" }
                payload["unmeasured"] = unmeasured.map { "\($0)" }.sorted()
                payload["remeasure"] = AtlasQualification.remeasure(
                    drifts: drifts, unmeasured: unmeasured)
            }
            // The EXIT CODE carries the verdict, not just the JSON. A probe that answers 0 while
            // printing `no_baselines` teaches a caller to read the text, and a caller reading text
            // is the shape a `grep`-based gate had before it was fixed this week. Named by review.
            let probePassed: Bool
            if case let .diffed(verdict, _, _, _) = outcome { probePassed = verdict == .reuseFull }
            else { probePassed = false }
            if let data = try? JSONSerialization.data(
                withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
                writeStdout(String(decoding: data, as: UTF8.self) + "\n")
                return probePassed ? 0 : 1
            }
            writeStdout("{\"ok\":false,\"error\":\"could not encode the probe\"}\n")
            return 1
        }

        if arguments.contains("--ax-snapshot") {
            guard let window = AXLogicProElements.mainWindow() else {
                writeStdout("{\"ok\":false,\"error\":\"no main window\"}\n")
                return 1
            }
            let scope = arguments.drop(while: { $0 != "--ax-snapshot-scope" })
                .dropFirst().first ?? "window"
            let locale = arguments.drop(while: { $0 != "--ax-snapshot-locale" })
                .dropFirst().first ?? "unknown"
            let root: AXUIElement
            // A named scope resolves through the code production uses, not through a description
            // match. The control bar needs it: two nested groups carry that description (#628), so
            // the census route refuses as ambiguous and no baseline could ever cover `.controlBar`.
            // `getControlBar` already discriminates them by the property callers depend on — the
            // bar you can find a transport control in.
            var scopeLabel = scope
            // Set where the tool resolved the element itself and then asked what it is called.
            // `AXSnapshot.restorableRootDescription` owns the rule; this only supplies the answer.
            var resolvedDescription: String?
            if scope == "control-bar" {
                guard let bar = AXLogicProElements.getControlBar() else {
                    writeStdout("{\"ok\":false,\"error\":\"getControlBar found no bar to capture\"}\n")
                    return 1
                }
                root = bar
                // Filed under the label Logic actually used, so the fixture says which locale's
                // string was resolved rather than the argument that asked for it.
                scopeLabel = AXHelpers.getDescription(bar, runtime: .production) ?? scope
                resolvedDescription = AXHelpers.getDescription(bar, runtime: .production)
            } else if scope == "window" {
                root = window
            } else if let scoped = AXLocalePolicy.censusDescendant(
                of: window, role: "AXGroup",
                matching: AXLocalePolicy.LabelSet(canonical: scope, variants: [],
                                                  rationale: "ax-snapshot scope"),
                mode: .exactStrict, maxDepth: 8, outsideContentTables: true, runtime: .production).element {
                root = scoped
            } else {
                writeStdout("{\"ok\":false,\"error\":\"no unambiguous container described \(scope)\"}\n")
                return 1
            }
            let document = AXSnapshot.Document(
                // Not read from Logic: no accessor exposes its version, and inventing one here
                // would put a number in a fixture that nothing measured. The capture is filed under
                // whatever the operator names it.
                logicVersion: arguments.drop(while: { $0 != "--ax-snapshot-version" })
                    .dropFirst().first ?? "unspecified",
                locale: locale,
                scope: scopeLabel,
                capturedFrom: "ax",
                root: AXSnapshot.restorableRootDescription(
                    scope: scope, resolvedDescription: resolvedDescription
                ).map {
                    AXSnapshot.scopedRoot(
                        AXSnapshot.capture(root, runtime: .production), readBackDescription: $0)
                } ?? AXSnapshot.capture(root, runtime: .production)
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            if let data = try? encoder.encode(document) {
                writeStdout(String(decoding: data, as: UTF8.self) + "\n")
                return 0
            }
            writeStdout("{\"ok\":false,\"error\":\"could not encode the snapshot\"}\n")
            return 1
        }

        if arguments.contains("--probe-selection-census") {
            guard let window = AXLogicProElements.mainWindow() else {
                writeStdout("{\"ok\":false,\"error\":\"no main window\"}\n")
                return 1
            }
            let ax = AXLogicProElements.Runtime.production.ax
            var results: [[String: Any]] = []

            func record(_ site: String, _ gathered: Int, _ survivors: Int) {
                results.append([
                    "site": site,
                    "gathered": gathered,
                    "survivors": survivors,
                    // The whole point: a predicate that leaves one has identified something. One
                    // that leaves several has narrowed and then still taken tree order.
                    "identified": survivors == 1,
                ])
            }

            let groups8 = AXHelpers.findAllDescendants(
                of: window, role: "AXGroup", maxDepth: 8, outsideContentTables: true, runtime: ax)
            record("AXLogicProElements.isTrackHeadersGroup",
                   groups8.count,
                   groups8.filter { AXLogicProElements.isTrackHeadersGroup($0, runtime: ax) }.count)

            let groups6 = AXHelpers.findAllDescendants(
                of: window, role: "AXGroup", maxDepth: 6, outsideContentTables: true, runtime: ax)
            record("AXLogicProElements.looksLikeTransportContainer",
                   groups6.count,
                   groups6.filter { AXLogicProElements.looksLikeTransportContainer($0, runtime: ax) }.count)
            // The row above is the RAW discriminator's survivor count. It is not what the site
            // resolves to any more: `getTransportBar` narrows those survivors by the control-bar
            // label and the holds-a-control test, and refuses unless exactly one is left. Measuring
            // only the raw count would keep reporting the site as ambiguous after it stopped being.
            let transportSurvivors = groups6.filter {
                AXLogicProElements.looksLikeTransportContainer($0, runtime: ax)
            }
            record("AXLogicProElements.getTransportBar (after narrowing)",
                   transportSurvivors.count,
                   AXLogicProElements.transportContainerFinalists(
                       among: transportSurvivors, runtime: ax).count)

            // Sites whose collection is gathered from something other than the window. The input is
            // resolved through the product's own accessor, so a site that cannot be reached in this
            // UI state is reported as unreachable rather than as zero — those are different facts
            // and only one of them is about the code.
            if let controlBar = AXLogicProElements.getControlBar() {
                let barGroups = AXHelpers.findAllDescendants(
                    of: controlBar, role: "AXGroup", maxDepth: 8, runtime: ax)
                record("AXLocalePolicy.playheadPositionGroupLabel (inside the control bar)",
                       barGroups.count,
                       barGroups.filter {
                           AXLocalePolicy.playheadPositionGroupLabel.matches(
                               AXHelpers.getDescription($0, runtime: ax), mode: .exactStrict)
                       }.count)
            } else {
                results.append(["site": "AXLocalePolicy.playheadPositionGroupLabel (inside the control bar)",
                                "unreachable": "no control bar in this UI state"])
            }

            // The toggle locator was deliberately absent here. Its predicate closes over a
            // `labels: [String]` PARAMETER, so a survivor count taken with one label set says as
            // much about the argument as about the tree, and parameterised sites needed their
            // callers enumerated first.
            //
            // They are enumerated now, and the answer is why this can be measured: there are
            // exactly THREE production callers — mute, solo, arm — and every one passes a fixed
            // `AXLocalePolicy` set rather than an arbitrary array. So the three rows below carry
            // the product's own arguments, not a probe author's choice, and the count means what
            // the other rows mean.
            //
            // The predicate is called, not reimplemented: `trackToggleCandidates` is the same
            // function `findTrackToggleControl` selects from.
            if let header = AXLogicProElements.findTrackHeader(at: 0) {
                let boxes = AXHelpers.findAllDescendants(
                    of: header, role: "AXCheckBox", maxDepth: 4, runtime: ax)
                for (site, labels) in [
                    ("AXLogicProElements.findTrackMuteButton",
                     AXLocalePolicy.trackMuteButton.labels),
                    ("AXLogicProElements.findTrackSoloButton",
                     AXLocalePolicy.trackSoloButton.labels),
                    ("AXLogicProElements.findTrackArmButton",
                     AXLocalePolicy.trackRecordEnableCheckbox.labels),
                    ("AXLogicProElements.inputMonitoringControl",
                     AXLocalePolicy.trackInputMonitoringButton.labels),
                ] {
                    // Still the product's own predicate — `trackToggleCandidates` resolves through
                    // the selector atlas now, and this calls it rather than a copy, which is the
                    // rule this census has enforced on itself since it was written.
                    record(site + " (atlas)", boxes.count,
                           AXLogicProElements.trackToggleCandidates(
                               among: boxes, labels: labels, runtime: ax).count)
                }
            } else {
                results.append(["site": "AXLogicProElements.findTrackMute/Solo/ArmButton",
                                "unreachable": "no track header at index 0 in this UI state"])
            }

            if let header = AXLogicProElements.findTrackHeader(at: 0) {
                let sliders = AXHelpers.findAllDescendants(
                    of: header, role: "AXSlider", maxDepth: 4, runtime: ax)
                // The PRODUCT's predicate, called — not a copy of it. The first version of this
                // block reimplemented the closure from `findPanControlInHeader` verbatim, which is
                // the exact thing this issue is a census of and which I had refused four times in
                // its thread. A copy drifts, and then the probe measures a rule the product no
                // longer runs.
                record("AXLogicProElements.findPanControlInHeader (header pan slider)",
                       sliders.count,
                       AXLogicProElements.headerPanSliderCandidates(
                           among: sliders, runtime: ax).count)
            } else {
                results.append(["site": "AXLogicProElements.findPanControlInHeader (header pan slider)",
                                "unreachable": "no track header at index 0 in this UI state"])
            }

            // The mixer strip pair. Both have an UNCONDITIONAL positional fallback when their
            // discriminator finds nothing — `sliders.first` and `sliders[1]` — so what matters here
            // is not only how many survive the predicate but whether the predicate finds anything
            // at all. A survivor count of zero means the site is selecting by index, which is this
            // issue's sentence written literally.
            let mixerLookup = AXLogicProElements.mixerAreaLookup()
            let mixerArea = mixerLookup.mixer
            let strips = mixerArea.flatMap {
                AXLogicProElements.mixerChannelStrips(in: $0, runtime: ax)
            }
            if let strip = strips?.first {
                let sliders = AXHelpers.findAllDescendants(
                    of: strip, role: "AXSlider", maxDepth: 4, runtime: ax)
                // The ADOPTED predicate, not the one it replaced. `findVolumeFader` resolves
                // through the selector atlas now, and measuring `sliderText(_:).isVolumeFader`
                // here would report a rule the product no longer runs — the exact drift this
                // census exists to catch, committed by the census.
                record("AXLogicProElements.findVolumeFader (atlas)",
                       sliders.count,
                       sliders.filter { slider in
                           resolve(AXLogicProElements.volumeFaderSelector,
                                   in: [AXResolvableCandidate.make(from: slider, runtime: ax)],
                                   locale: "any") == .exact(index: 0)
                       }.count)
                record("AXLogicProElements.findPanControl (falls back to sliders[1])",
                       sliders.count,
                       sliders.filter { AXLogicProElements.sliderText($0, runtime: ax).isPanControl }.count)
            } else {
                // #982: a Mixer whose children did not read is not a Mixer with no strips.
                results.append(["site": "AXLogicProElements.findVolumeFader/.findPanControl",
                                "unreachable": mixerLookup.childrenUnread || (mixerArea != nil && strips == nil)
                                    ? "the mixer's children did not read in this UI state"
                                    : "no mixer channel strip in this UI state"])
            }

            // Does the discriminated sibling accessor resolve, and is its answer the same element
            // the transport scan takes first? That is the whole question behind "is this a contract
            // decision or a missing composition" — and it is measurable, not arguable.
            let controlBar = AXLogicProElements.getControlBar()
            let scanFirst = AXLogicProElements.transportContainerCandidates(
                among: AXHelpers.findAllDescendants(of: window, role: "AXGroup", maxDepth: 6, outsideContentTables: true, runtime: ax)
            ).first
            results.append([
                "site": "getControlBar() vs the transport scan's first survivor",
                "controlBarResolves": controlBar != nil,
                "scanReturnsSomething": scanFirst != nil,
                "sameElement": (controlBar != nil && scanFirst != nil)
                    ? CFEqual(controlBar!, scanFirst!) : false,
            ])

            let payload: [String: Any] = ["ok": true, "sites": results]
            let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
            guard let data, let text = String(data: data, encoding: .utf8) else {
                writeStdout("{\"ok\":false,\"error\":\"could not encode the census\"}\n")
                return 1
            }
            writeStdout(text + "\n")
            return 0
        }

        if arguments.contains("--probe-control-bar-census") {
            // #1565: read-only. Runs each Control Bar census pass once and names where it stopped.
            guard let window = AXLogicProElements.mainWindow() else {
                writeStdout("{\"ok\":false,\"error\":\"no Logic Pro main window\"}\n")
                return 1
            }
            let payload = ControlBarCensusProbe.report(
                window: window, runtime: AXLogicProElements.Runtime.production.ax)
            guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
                  let text = String(data: data, encoding: .utf8) else {
                writeStdout("{\"ok\":false,\"error\":\"could not encode the probe\"}\n")
                return 1
            }
            writeStdout(text + "\n")
            return 0
        }

        if arguments.contains("--request-permissions") {
            return Int(PermissionRequester.run(write: writeStderr))
        }

        if arguments.contains("--check-permissions") {
            let status = permissionCheck?() ?? PermissionChecker.check()
            writeStderr(status.summary + "\n")
            return status.allGranted ? 0 : 1
        }

        if let option = arguments.dropFirst().first, option.hasPrefix("-") {
            writeStderr("Unknown option: \(option)\n")
            return 1
        }

        let server = serverFactory()

        // SIGTERM / SIGINT → coordinated shutdown, then exit. Pre-fix the
        // handlers called `exit(0)` directly which skipped the AX poller,
        // channel transports, and virtual MIDI port teardown — leaking
        // resources every time a supervisor restarted the process.
        //
        // The handlers run on a dedicated background queue (not `.main`). Cleanup is bounded by
        // `DisconnectShutdown`'s watchdog; on overrun it exits non-zero so a supervisor can notice.
        let signalQueue = DispatchQueue(label: "logic-pro-mcp.signal")
        let signalSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: signalQueue)
        let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: signalQueue)
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)
        ignoreBrokenPipeSignal()

        // #1565: one shutdown owns teardown for every cause. Stdin EOF/error and EPIPE on stdout
        // arrive from the transport; SIGTERM, SIGINT, SIGHUP and the parent's exit are caught here.
        // The parent watch matters because a dead client is NOT an EOF while any other process
        // still holds the write end of our stdin. See `DisconnectShutdown` for the order and bounds.
        let disconnect = DisconnectShutdown(
            inFlightMutation: { [server] in server.inFlightMutation() },
            pendingReplies: { ClientDisconnect.responses.pending },
            flushFailed: { ClientDisconnect.responses.flushFailed },
            closeStartup: { server.closeStartup() },
            stop: { [server] in await server.stop() },
            exitProcess: { exit($0) },
            enterQuietLogging: { Log.output = { BestEffortStderr.write($0) } },
            log: { Log.info($0, subsystem: "main") }
        )
        ClientDisconnect.install { disconnect.trigger(reason: $0) }
        signalSource.setEventHandler { disconnect.trigger(reason: "SIGTERM") }
        intSource.setEventHandler { disconnect.trigger(reason: "SIGINT") }
        signalSource.resume()
        intSource.resume()
        let hupSource = DispatchSource.makeSignalSource(signal: SIGHUP, queue: signalQueue)
        signal(SIGHUP, SIG_IGN)
        hupSource.setEventHandler { disconnect.trigger(reason: "SIGHUP") }
        hupSource.resume()
        let parentWatch = ClientDisconnect.watchParent(getppid(), queue: signalQueue) {
            disconnect.trigger(reason: "parent_exited")
        }
        defer { ClientDisconnect.install(nil) }

        do {
            try await server.start()
            if disconnect.isInProgress {
                // The shutdown owns the exit; returning here would race it to `exit`.
                await ClientDisconnect.parkUntilExit()
            }
            withExtendedLifetime((hupSource, parentWatch)) {}
            return 0
        } catch {
            Log.error("Server failed: \(error)", subsystem: "main")
            return 1
        }
    }

    /// CLI usage printed by `--help`. Kept in sync with the command branches
    /// below and the CLI surface documented in docs/SETUP.md.
    static let usageText = """
        \(ServerConfig.serverName) \(ServerConfig.serverVersion) — Logic Pro MCP server

        USAGE:
          LogicProMCP                          Start the MCP server over stdio (default; used by an MCP client)
          LogicProMCP --help, -h               Print this help and exit
          LogicProMCP --version, -V            Print the version and exit
          LogicProMCP --probe-event-list       Read the open Event List note table once and print JSON; exit
          LogicProMCP --probe-locator-census <AXRole> [--probe-locator-depth N] [--probe-locator-from <AXDescription>]
                                               Count the descendants of the main window with that
                                               role and print JSON; exit. Observation only.
                                               Observation only: it selects nothing and writes nothing.
          LogicProMCP doctor [--json|--report] [--verbose|--quiet] [--check-updates] [--strict] [--profile <core|mixer|keycmd|legacy-scripter|full>] [--client <claude-code|claude-desktop|cursor|vscode|codex|windsurf|zed|terminal|custom>]
                                               Print a diagnostic report and exit
          LogicProMCP lifecycle <install|update|uninstall> [--json]
                                               Print a read-only lifecycle plan and exit
          LogicProMCP <install|update|uninstall> --dry-run [--json]
                                               Print a read-only lifecycle plan and exit
          LogicProMCP --check-permissions      Print macOS permission status and exit (non-zero if not ready)
          LogicProMCP --request-permissions    Show the macOS permission prompts as LogicProMCP itself (the way a
                                               desktop client that disclaims responsibility launches it), then print the result
          LogicProMCP --qualify --out <attestation.json> [--require-atlas] [--mutate-open-project] [--cases <cases.json>] [--waivers <waivers.json>] [--release-version <version>] [--variant <desktop|creator>] [--locale <en|ko>] [--profile <core|full>] [--cache <cold|warm>]
                                               Drive the packaged binary over stdio and write a live qualification attestation.
                                               Exits non-zero if any case FAILED (a declared deferral is not a failure).
                                               --require-atlas captures required Desktop en/ko scopes: trackHeaderRail and controlBar.
                                               Set LOGIC_MCP_ATLAS_BASELINES to a matching locale directory containing both baselines.
                                               --mutate-open-project WRITES TO THE PROJECT LOGIC HAS OPEN: it renames a
                                               track, creates and deletes markers, sets the tempo and moves faders. Without
                                               it every mutating operation is withheld and reported live_mutation_not_run.
          LogicProMCP --list-approvals         List legacy manual-channel compatibility records and exit
          LogicProMCP --approve-channel <MIDIKeyCommands|Scripter> [--approval-note <note>]
                                               Record a legacy compatibility assertion; does not qualify unattended execution
          LogicProMCP --skip-channel <MIDIKeyCommands|Scripter> [--skip-note <note>]
                                               Record a legacy compatibility skip; does not qualify unattended execution
          LogicProMCP --revoke-channel <MIDIKeyCommands|Scripter>
                                               Remove a legacy compatibility record and exit

        With no arguments the binary runs as an MCP stdio server. See docs/SETUP.md for setup.
        """

    /// Ignore SIGPIPE (set disposition to `SIG_IGN`) so a client that closes the
    /// read end of our stdout mid-frame turns the raw `Darwin.write` in
    /// `SerializedStdioTransport` into an EPIPE the write loop already handles —
    /// NOT a default-disposition process kill. Without this the server dies
    /// (signal 13) the instant a peer hangs up. Extracted so the regression test
    /// can install the exact production guard (see `SIGPIPERegressionTests`).
    static func ignoreBrokenPipeSignal() {
        signal(SIGPIPE, SIG_IGN)
    }

    /// True when a terminal global flag (`--version`, `--help`, …) appears
    /// anywhere in the user-supplied arguments (the program path at index 0 is
    /// ignored). These flags print-and-exit, so they are checked before any
    /// subcommand parsing or server startup.
    private static func hasFlag(_ flag: String, or alias: String? = nil, in arguments: [String]) -> Bool {
        let userArgs = arguments.dropFirst()
        return userArgs.contains(flag) || (alias.map { userArgs.contains($0) } ?? false)
    }

    private static func optionValue(_ option: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: option), arguments.indices.contains(index + 1) else {
            return nil
        }
        return arguments[index + 1]
    }

    private static func isDoctorCommand(_ arguments: [String]) -> Bool {
        Array(arguments.dropFirst()).first == "doctor"
    }

    private static func lifecycleCommand(_ arguments: [String]) -> SetupLifecycle.Command? {
        guard let first = Array(arguments.dropFirst()).first else { return nil }
        return SetupLifecycle.Command(rawValue: first)
    }

    private static func isLifecycleSubcommand(_ arguments: [String]) -> Bool {
        Array(arguments.dropFirst()).first == "lifecycle"
    }

    /// The action following the `lifecycle` verb, e.g. `lifecycle install` →
    /// `.install`. The first non-flag token after `lifecycle` is the action, so
    /// `lifecycle install --json` and `lifecycle --json install` both resolve.
    /// Returns nil for a missing or unrecognized action (→ usage error).
    private static func lifecycleSubcommandAction(_ arguments: [String]) -> SetupLifecycle.Command? {
        guard let actionRaw = arguments.dropFirst(2).first(where: { !$0.hasPrefix("-") }) else {
            return nil
        }
        return SetupLifecycle.Command(rawValue: actionRaw)
    }
}
