import Foundation

extension SetupDoctor {
    /// Fixed words for the Apple Events target, keyed by built-in identifiers only. The SQL may also
    /// match identifiers a manifest supplies, which widens what is queried. Printing never widens:
    /// any identifier missing from this table is printed as `another application`.
    private static let appleEventsTargetLabels: [String: String] = LogicProVariantPolicy.builtIn.reduce(
        into: ["com.apple.systemevents": "systemevents"]
    ) { $0[$1.bundleID] = $1.processName.lowercased().replacingOccurrences(of: " ", with: "-") }

    static func parseTCCRows(_ output: String) -> [TCCRow] {
        output.split(separator: "\n").compactMap { line in
            let columns = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard columns.count >= 4, let authValue = Int(columns[2]) else { return nil }
            return TCCRow(
                service: columns[0],
                client: columns[1],
                authValue: authValue,
                indirectObjectIdentifier: columns[3]
            )
        }
    }


    static func mapTCCQueryOutcome(_ outcome: TCCQueryOutcome) -> TCCCrossContextProbe {
        switch outcome {
        case .fullDiskAccessUnavailable:
            return .skipped(reason: .fullDiskAccessUnavailable)
        case .queryUnavailable:
            return .skipped(reason: .tccQueryUnavailable)
        case .schemaMismatch:
            return .skipped(reason: .tccSchemaMismatch)
        case let .rows(rows):
            // Historical context only (#1596). A row records what one client holds, not what the
            // measured principal holds, so this path reports counts and fixed labels and never a
            // grant, a denial, or a pass.
            let recognised = tccFindings(rows)
            guard !recognised.isEmpty else { return .skipped(reason: .principalNotFound) }
            let unrecognised = rows.count - recognised.count
            return .recorded(
                "recognised_entries=\(recognised.count);unrecognised_entries=\(unrecognised);"
                    + recognised.joined(separator: ",")
            )
        }
    }


    /// One entry per row whose client is on the closed list of recognised hosts. The entry has no
    /// authorization state: a database row is not evidence about the measured principal.
    static func tccFindings(_ rows: [TCCRow]) -> [String] {
        rows.compactMap { row in
            guard TCCResponsibility.knownTCCClientLabel(for: row.client) != nil
                || TCCResponsibility.isProductExecutable(tccClient: row.client) else { return nil }
            let service = redactedTCCService(row.service, indirectObjectIdentifier: row.indirectObjectIdentifier)
            return "service=\(service);principal_hint=\(redactedTCCPrincipal(row.client))"
        }
    }


    private static func redactedTCCService(_ service: String, indirectObjectIdentifier: String) -> String {
        if service == "kTCCServiceAccessibility" { return "accessibility" }
        if service == "kTCCServicePostEvent" { return "post_event" }
        if service == "kTCCServiceAppleEvents" {
            let target = appleEventsTargetLabels[indirectObjectIdentifier] ?? "another application"
            return "appleevents:\(target)"
        }
        return "unknown"
    }


    /// Every `client` value from the database goes through the same fixed-label rule as the rest of
    /// the permission output; the row's own text is never copied.
    private static func redactedTCCPrincipal(_ client: String) -> String {
        TCCResponsibility.publicLabel(forTCCClient: client)
    }


}
