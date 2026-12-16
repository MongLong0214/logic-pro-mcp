import ApplicationServices
import CryptoKit
import Foundation

/// Reads Logic's host-provided Controls view. This is deliberately
/// observation-only: it never treats AX settable state as a successful
/// write/readback round trip.
///
/// `logic_plugins.get_host_parameter_manifest` calls this producer only after
/// resolving one occupied target reference, acquiring its exact plug-in editor,
/// and confirming Controls view. The producer still makes no reachability,
/// approval, or write-authority decision of its own.
enum ControlsViewParameterEnumerator {
    enum PluginNameSource: String, Codable, Equatable, Sendable {
        case directWindowStaticText
    }

    /// Evidence retained beside the manifest because the display name is not a
    /// canonical plug-in identity. Controls view exposes these AX facts, but it
    /// exposes no measured canonical AU/component identifier.
    struct IdentityEvidence: Codable, Equatable, Sendable {
        let pluginName: String
        let pluginNameSource: PluginNameSource
        let windowTitle: String
        let directStaticTextValues: [String]
        let observedWindowAXIdentifier: String?
        let canonicalPluginIdentifier: String?
    }

    enum RowClassification: Equatable, Sendable {
        /// A labelled row whose AXCell contains exactly one supported control.
        /// The value readability is retained so an addressable control with no
        /// readable value is never misrepresented as readback-capable.
        case parameter(
            controlRole: GenericParameterControlRole,
            valueIsReadable: Bool
        )
        /// No supported control shares a cell with a row label.
        case refusedNoControl
        /// A row maps to more than one supported control, so selecting one
        /// would inherit AX traversal order rather than an address.
        case refusedAmbiguousControl(roles: [String])
        /// The label and the supported control occurred in different cells.
        case refusedUnpairedLabelAndControl
        /// An empty label cannot form a stable row address.
        case refusedEmptyLabel
        /// Logic's inactive placeholder label cannot form a stable row address.
        case refusedPlaceholderLabel
        /// Multiple label candidates make the row address ambiguous.
        case refusedAmbiguousLabel

        fileprivate var signatureState: String {
            switch self {
            case .parameter(let role, true):
                return "parameter_readable_\(role.rawValue)"
            case .parameter(let role, false):
                return "parameter_unreadable_\(role.rawValue)"
            case .refusedNoControl:
                return "refused_no_control"
            case .refusedAmbiguousControl(let roles):
                return "refused_ambiguous_control_\(roles.joined(separator: ","))"
            case .refusedUnpairedLabelAndControl:
                return "refused_unpaired_label_and_control"
            case .refusedEmptyLabel:
                return "refused_empty_label"
            case .refusedPlaceholderLabel:
                return "refused_placeholder_label"
            case .refusedAmbiguousLabel:
                return "refused_ambiguous_label"
            }
        }
    }

    /// The exact JSON-safe scalar observed from a control's AXValue. This is
    /// dynamic read evidence only: it is deliberately excluded from the UI
    /// signature and manifest fingerprint and carries no unit or write claim.
    enum ObservedRawValue: Equatable, Sendable {
        case boolean(Bool)
        case integer(Int64)
        case number(Double)
        case string(String)
        case unsignedInteger(UInt64)

        // Preserve raw text verbatim even when it cannot establish a readback.
        var isReadable: Bool {
            if case .string(let text) = self {
                return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return true
        }

        var jsonValue: Any {
            switch self {
            case .boolean(let value):
                return value
            case .integer(let value):
                return value
            case .number(let value):
                return value
            case .string(let value):
                return value
            case .unsignedInteger(let value):
                return value
            }
        }
    }

    struct RowObservation: Equatable, Sendable {
        let rowIndex: Int
        let observedLabel: String?
        /// Every supported role found in the row's AXCells, including roles
        /// on rows refused for their label. This makes the read observation
        /// auditable without pretending an unaddressable row is writable.
        let controlRoles: [String]
        let observedRawValue: ObservedRawValue?
        let valueDescription: String?
        let valueIsSettable: Bool?
        let classification: RowClassification
    }

    struct Result: Equatable, Sendable {
        let manifest: PluginCapabilityManifest
        let rowObservations: [RowObservation]
        let identityEvidence: IdentityEvidence
    }

    /// Enumerate the measured Controls-view table in an already-open plug-in
    /// editor. The caller supplies the host/build fingerprint because the
    /// measured AX tree contains no trustworthy plug-in build identity.
    static func enumerate(
        in editorWindow: AXUIElement,
        buildFingerprint: String,
        expectedWindowTitle: String? = nil,
        exactPluginName: String? = nil,
        expectedTable: AXUIElement? = nil,
        runtime: AXHelpers.Runtime = .production
    ) -> Result? {
        let trimmedBuildFingerprint = buildFingerprint.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard !trimmedBuildFingerprint.isEmpty,
              role(of: editorWindow, runtime: runtime) == (kAXWindowRole as String),
              let identityEvidence = identityEvidence(
                  for: editorWindow, expectedWindowTitle: expectedWindowTitle,
                  exactPluginName: exactPluginName, runtime: runtime
              ),
              let table = controlsTable(in: editorWindow, runtime: runtime),
              expectedTable.map({ CFEqual(table, $0) }) ?? true,
              let rows = rows(in: table, runtime: runtime),
              controlsViewStateIsBound(rows: rows, runtime: runtime) else {
            return nil
        }

        var parameters: [GenericPluginParameter] = []
        var observations: [RowObservation] = []
        var rowSignatures: [RowSignature] = []
        var observedRowStructures: [PhysicalRowStructure] = []
        var observedCells: [AXUIElement] = []
        var observedLabels: [AXUIElement] = []
        guard var ownership = ControlsViewBooleanParameterWriter.ControlOwnership(
            in: editorWindow, runtime: runtime
        ) else { return nil }

        for (rowIndex, row) in rows.enumerated() {
            // A failed AXValue read for a label has neither established an
            // empty label nor a stable UI signature. Refuse the whole
            // manifest: hashing `nil` would alias distinct unreadable labels.
            guard let rowRead = readRow(row, runtime: runtime) else {
                return nil
            }
            observedRowStructures.append(rowRead.physicalStructure)
            for cell in rowRead.cells {
                guard !observedCells.contains(where: {
                    CFEqual($0, cell)
                }) else {
                    return nil
                }
                observedCells.append(cell)
            }
            for label in rowRead.labelElements {
                guard !observedLabels.contains(where: {
                    CFEqual($0, label)
                }) else {
                    return nil
                }
                observedLabels.append(label)
            }
            for control in rowRead.controls {
                guard ownership.record(control.element) else { return nil }
            }

            let classification: RowClassification
            let label: String?
            let parameterControl: ControlObservation?

            if rowRead.labels.count > 1 {
                label = nil
                parameterControl = nil
                classification = .refusedAmbiguousLabel
            } else if let candidate = rowRead.pairedCandidates.only {
                label = candidate.label
                if rowRead.controls.count == 1 {
                    parameterControl = candidate.control
                    classification = classify(
                        for: candidate.label,
                        control: candidate.control
                    )
                } else {
                    parameterControl = nil
                    classification = .refusedAmbiguousControl(
                        roles: rowRead.controls.map { $0.role.rawValue }.sorted()
                    )
                }
            } else if let onlyLabel = rowRead.labels.only {
                label = onlyLabel
                parameterControl = nil
                classification = classificationForUnpairedRow(rowRead, label: onlyLabel)
            } else {
                label = nil
                parameterControl = nil
                classification = .refusedEmptyLabel
            }

            let observedRoleStrings = rowRead.controls.map { $0.role.rawValue }.sorted()
            let controlForObservation = parameterControl ?? rowRead.controls.only
            observations.append(RowObservation(
                rowIndex: rowIndex,
                observedLabel: label,
                controlRoles: observedRoleStrings,
                observedRawValue: controlForObservation?.observedRawValue,
                valueDescription: controlForObservation?.valueDescription,
                valueIsSettable: controlForObservation?.valueIsSettable,
                classification: classification
            ))
            rowSignatures.append(RowSignature(
                label: label,
                ambiguousLabels: rowRead.labels.count > 1 ? rowRead.labels : nil,
                controlRoles: observedRoleStrings,
                refusalState: classification.signatureState
            ))

            guard case let .parameter(controlRole, valueIsReadable) = classification,
                  let label,
                  parameterControl != nil else {
                continue
            }

            let parameterName = colonStrippedParameterName(label)
            parameters.append(GenericPluginParameter(
                parameterRef: TargetReference(rawValue: "controls_view_row_\(rowIndex)"),
                name: parameterName,
                // AX's settable claim is not a write/readback round trip. A
                // readable value supports only readback; unreadable values are
                // retained as addressable but unsupported observations.
                valueKind: valueIsReadable ? .normalizedReadbackOnly : .unsupported,
                controlRole: controlRole,
                page: 0,
                // Preserve the table's physical row offset. In particular,
                // refusing '-' rows must never renumber later parameters.
                index: rowIndex
            ))
        }

        // A manifest spans several AX reads. Re-read the table's physical rows,
        // cells, labels, and controls after the scan so a virtualized/re-rendered
        // table cannot combine observations from one structure with a `complete`
        // claim for another. Dynamic parameter values remain outside this
        // identity check.
        guard let finalRows = Self.rows(in: table, runtime: runtime),
              finalRows.count == rows.count,
              zip(rows, finalRows).allSatisfy({ original, final in
                  CFEqual(original, final)
              }),
              zip(finalRows, observedRowStructures).allSatisfy({ row, initial in
                  guard let final = physicalRowStructure(in: row, runtime: runtime) else {
                      return false
                  }
                  return samePhysicalStructure(initial, final)
              }) else {
            return nil
        }

        // A detached table can still answer AXRows. Require the editor to
        // expose that same table as its only Controls table after the scan.
        guard let finalTable = controlsTable(in: editorWindow, runtime: runtime),
              CFEqual(table, finalTable) else { return nil }

        // A reused editor can keep the same Controls rows while its header
        // changes. Recheck the display evidence used in the fingerprint,
        // preserving the caller's exact title and plug-in requirements.
        // Swift string equality folds canonical Unicode equivalents. The
        // encoded fingerprint preserves their different byte sequences.
        guard let finalIdentity = Self.identityEvidence(
            for: editorWindow, expectedWindowTitle: expectedWindowTitle,
            exactPluginName: exactPluginName, runtime: runtime
        ), fingerprint(finalIdentity) == fingerprint(identityEvidence) else { return nil }

        // This covers row label changes AND every observed trait that changes
        // whether a row is a parameter: paired control roles, readable-value
        // state, and the explicit refusal state. Values themselves are not
        // hashed: they move during ordinary plug-in use.
        let uiSignatureFingerprint = fingerprint(UISignature(orderedRows: rowSignatures))
        let manifestFingerprint = fingerprint(ManifestFingerprintInput(
            provider: .controlsViewAX,
            pluginName: identityEvidence.pluginName,
            buildFingerprint: trimmedBuildFingerprint,
            uiSignatureFingerprint: uiSignatureFingerprint,
            parameters: parameters,
            approved: false,
            identityEvidence: identityEvidence
        ))
        let manifest = PluginCapabilityManifest(
            provider: .controlsViewAX,
            pluginName: identityEvidence.pluginName,
            buildFingerprint: trimmedBuildFingerprint,
            uiSignatureFingerprint: uiSignatureFingerprint,
            parameters: parameters,
            // A newly observed layout needs explicit human approval before the
            // existing gate can expose it to a host-verified write path.
            approved: false,
            manifestFingerprint: manifestFingerprint
        )
        return Result(
            manifest: manifest,
            rowObservations: observations,
            identityEvidence: identityEvidence
        )
    }

    /// The manifest-only producer for callers that do not need diagnostic row
    /// classifications or header-identity evidence.
    static func manifest(
        from editorWindow: AXUIElement,
        buildFingerprint: String,
        runtime: AXHelpers.Runtime = .production
    ) -> PluginCapabilityManifest? {
        enumerate(
            in: editorWindow,
            buildFingerprint: buildFingerprint,
            runtime: runtime
        )?.manifest
    }

    private static func controlsTable(
        in editorWindow: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> AXUIElement? {
        // The caller may pass only a plug-in AXWindow. A sole AXTable below an
        // arbitrary element could be a browser, marker list, or another
        // unrelated table and must not mint a plug-in manifest.
        guard role(of: editorWindow, runtime: runtime) == (kAXWindowRole as String)
        else {
            return nil
        }
        guard let scanned = descendants(
            of: editorWindow,
            maxDepth: 8,
            allowRows: true,
            runtime: runtime
        ) else {
            return nil
        }
        return scanned.filter { $0.role == (kAXTableRole as String) }
            .map(\.element)
            .only
    }

    private static func rows(
        in table: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> [AXUIElement]? {
        guard case let .success(candidates) = ControlsViewBooleanParameterWriter.controlsRows(
            in: table, runtime: runtime
        ), !candidates.isEmpty else { return nil }
        for (index, candidate) in candidates.enumerated() {
            guard !candidates[..<index].contains(where: {
                CFEqual($0, candidate)
            }) else {
                return nil
            }
        }
        return candidates
    }

    /// The Controls-view state is structurally bound to the observed AX shape:
    /// each table row has AXCells and the table contains a supported control
    /// in one of those cells. Label-only section rows remain observable as
    /// explicit refused rows, while a bare labels-only AXTable cannot qualify.
    private static func controlsViewStateIsBound(
        rows: [AXUIElement],
        runtime: AXHelpers.Runtime
    ) -> Bool {
        var tableHasControl = false
        for row in rows {
            guard let cells = rowCells(in: row, runtime: runtime) else {
                return false
            }
            for cell in cells {
                guard let contents = cellContents(in: cell, runtime: runtime) else {
                    return false
                }
                tableHasControl = tableHasControl || !contents.controls.isEmpty
            }
        }
        return tableHasControl
    }

    private static func readRow(
        _ row: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> RowRead? {
        var labelValues: [String] = []
        var labelElements: [AXUIElement] = []
        var controlsInRow: [ControlObservation] = []
        var pairedCandidates: [PairedCandidate] = []
        var physicalCells: [PhysicalCellStructure] = []

        guard let cells = rowCells(in: row, runtime: runtime) else {
            return nil
        }
        for cell in cells {
            guard let contents = cellContents(in: cell, runtime: runtime) else {
                return nil
            }
            let cellLabels = contents.labels
            let cellControls = contents.controls
            labelValues.append(contentsOf: cellLabels)
            labelElements.append(contentsOf: contents.labelElements)
            controlsInRow.append(contentsOf: cellControls)
            physicalCells.append(PhysicalCellStructure(
                cell: cell,
                labels: contents.labelElements,
                labelValues: cellLabels,
                controls: cellControls.map(\.element),
                controlRoles: cellControls.map(\.role)
            ))
            if let label = cellLabels.only, let control = cellControls.only {
                pairedCandidates.append(PairedCandidate(label: label, control: control))
            }
        }
        return RowRead(
            cells: cells,
            labels: labelValues,
            labelElements: labelElements,
            controls: controlsInRow,
            pairedCandidates: pairedCandidates,
            physicalStructure: PhysicalRowStructure(cells: physicalCells)
        )
    }

    private static func rowCells(
        in row: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> [AXUIElement]? {
        guard let scanned = descendants(
            of: row,
            maxDepth: 3,
            runtime: runtime
        ) else { return nil }
        // Cell-only classification would silently drop a competing label or
        // control under a sibling group. Require cell ancestry on every pass.
        guard !scanned.contains(where: {
            !$0.insideCell && ($0.role == (kAXStaticTextRole as String)
                || GenericParameterControlRole(rawValue: $0.role) != nil)
        }) else { return nil }
        let cells = scanned.filter { $0.role == (kAXCellRole as String) }.map(\.element)
        return cells.isEmpty ? nil : cells
    }

    private static func physicalRowStructure(
        in row: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> PhysicalRowStructure? {
        guard let cells = rowCells(in: row, runtime: runtime) else {
            return nil
        }
        var physicalCells: [PhysicalCellStructure] = []
        for cell in cells {
            guard let scanned = descendants(
                of: cell,
                maxDepth: 4,
                runtime: runtime
            ) else {
                return nil
            }
            // Virtualized controls may reuse the same handles under a different
            // label or role. Renew identity without sampling moving values again.
            guard case .values(let values) = labels(in: scanned, runtime: runtime) else { return nil }
            let controls = scanned.filter { GenericParameterControlRole(rawValue: $0.role) != nil }
            physicalCells.append(PhysicalCellStructure(
                cell: cell,
                labels: scanned.filter { $0.role == (kAXStaticTextRole as String) }.map(\.element),
                labelValues: values,
                controls: controls.map(\.element),
                controlRoles: controls.compactMap { GenericParameterControlRole(rawValue: $0.role) }
            ))
        }
        return PhysicalRowStructure(cells: physicalCells)
    }

    private static func samePhysicalStructure(
        _ initial: PhysicalRowStructure,
        _ final: PhysicalRowStructure
    ) -> Bool {
        initial.cells.count == final.cells.count
            && zip(initial.cells, final.cells).allSatisfy { initialCell, finalCell in
                CFEqual(initialCell.cell, finalCell.cell)
                    && initialCell.labelValues.elementsEqual(finalCell.labelValues, by: {
                        $0.utf8.elementsEqual($1.utf8)
                    })
                    && initialCell.controlRoles == finalCell.controlRoles
                    && samePhysicalElements(initialCell.labels, finalCell.labels)
                    && samePhysicalElements(initialCell.controls, finalCell.controls)
            }
    }

    private static func samePhysicalElements(
        _ initial: [AXUIElement],
        _ final: [AXUIElement]
    ) -> Bool {
        initial.count == final.count
            && zip(initial, final).allSatisfy { CFEqual($0, $1) }
    }

    /// Scans the complete cell subtree once, retaining the status of every
    /// child and role read before either labels or controls can influence row
    /// classification and the UI signature.
    private static func cellContents(
        in cell: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> CellContents? {
        guard let scanned = descendants(
            of: cell,
            maxDepth: 4,
            runtime: runtime
        ), case .values(let labels) = labels(in: scanned, runtime: runtime) else {
            return nil
        }
        return CellContents(
            labels: labels,
            labelElements: scanned.filter {
                $0.role == (kAXStaticTextRole as String)
            }.map(\.element),
            controls: controls(in: scanned, runtime: runtime)
        )
    }

    private static func labels(
        in descendants: [DescendantRead],
        runtime: AXHelpers.Runtime
    ) -> LabelRead {
        let textElements = descendants.filter {
            $0.role == (kAXStaticTextRole as String)
        }.map(\.element)
        var values: [String] = []
        for text in textElements {
            let valueRead: Swift.Result<AnyObject?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                text,
                kAXValueAttribute as String,
                runtime: runtime
            )
            switch valueRead {
            case .success(.some(let raw)):
                guard let value = raw as? String else {
                    return .unreadable
                }
                values.append(value.trimmingCharacters(in: .whitespacesAndNewlines))
            case .success(.none), .failure:
                return .unreadable
            }
        }
        return .values(values)
    }

    private static func controls(
        in descendants: [DescendantRead],
        runtime: AXHelpers.Runtime
    ) -> [ControlObservation] {
        descendants.compactMap { descendant in
            guard let role = GenericParameterControlRole(rawValue: descendant.role) else {
                return nil
            }
            let observedRawValue = observedRawValue(
                on: descendant.element,
                runtime: runtime
            )
            let description = valueDescription(
                on: descendant.element,
                runtime: runtime
            )
            return ControlObservation(
                element: descendant.element,
                role: role,
                valueIsReadable: observedRawValue?.isReadable == true || description != nil,
                observedRawValue: observedRawValue,
                valueDescription: description,
                valueIsSettable: AXHelpers.isAttributeSettable(
                    descendant.element,
                    kAXValueAttribute as String,
                    runtime: runtime
                )
            )
        }
    }

    private static func observedRawValue(
        on control: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> ObservedRawValue? {
        let valueRead: Swift.Result<AnyObject?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
            control,
            kAXValueAttribute as String,
            runtime: runtime
        )
        switch valueRead {
        case .success(.some(let raw)):
            return observedRawValue(raw)
        case .success(.none), .failure:
            return nil
        }
    }

    private static func observedRawValue(_ raw: AnyObject) -> ObservedRawValue? {
        if let value = raw as? String {
            return .string(value)
        }
        if CFGetTypeID(raw) == CFBooleanGetTypeID(), let value = raw as? Bool {
            return .boolean(value)
        }
        if let value = raw as? NSNumber {
            guard !(value is NSDecimalNumber) else {
                return nil
            }
            switch String(cString: value.objCType) {
            case "c", "s", "i", "l", "q":
                return .integer(value.int64Value)
            case "C", "S", "I", "L", "Q":
                return .unsignedInteger(value.uint64Value)
            case "f", "d":
                let number = value.doubleValue
                return number.isFinite ? .number(number) : nil
            default:
                return nil
            }
        }
        return nil
    }

    private static func valueDescription(
        on control: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> String? {
        let descriptionRead: Swift.Result<AnyObject?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
            control,
            kAXValueDescriptionAttribute as String,
            runtime: runtime
        )
        switch descriptionRead {
        case .success(.some(let raw)):
            return trimmed(raw as? String)
        case .success(.none), .failure:
            return nil
        }
    }

    // Check both field separators for empty and placeholder labels. Keep
    // full-width punctuation in real vendor names and in the raw row evidence.
    private static func labelRefusal(_ label: String) -> RowClassification? {
        let name = label.hasSuffix("\u{FF1A}")
            ? String(label.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            : colonStrippedParameterName(label)
        switch name {
        case "": return .refusedEmptyLabel
        case "-": return .refusedPlaceholderLabel
        default: return nil
        }
    }

    private static func classify(
        for label: String,
        control: ControlObservation
    ) -> RowClassification {
        if let refusal = labelRefusal(label) { return refusal }
        return .parameter(
            controlRole: control.role,
            valueIsReadable: control.valueIsReadable
        )
    }

    private static func classificationForUnpairedRow(
        _ row: RowRead,
        label: String
    ) -> RowClassification {
        if let refusal = labelRefusal(label) { return refusal }
        if row.controls.isEmpty {
            return .refusedNoControl
        }
        if row.controls.count > 1 {
            return .refusedAmbiguousControl(
                roles: row.controls.map { $0.role.rawValue }.sorted()
            )
        }
        return .refusedUnpairedLabelAndControl
    }

    private static func identityEvidence(
        for editorWindow: AXUIElement,
        expectedWindowTitle: String?,
        exactPluginName: String?,
        runtime: AXHelpers.Runtime
    ) -> IdentityEvidence? {
        // A missing, empty, malformed, or unreadable title cannot establish
        // which direct header text is the track. Refuse rather than weakening
        // the exclusion and accidentally promoting the track name.
        let titleRead: Swift.Result<AnyObject?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
            editorWindow,
            kAXTitleAttribute as String,
            runtime: runtime
        )
        guard case .success(.some(let rawTitle)) = titleRead,
              let title = rawTitle as? String, let trackLabel = trimmed(title),
              expectedWindowTitle.map({ title.utf8.elementsEqual($0.utf8) }) ?? true else {
            return nil
        }
        guard case .success(let children) = AXHelpers.childrenResult(
            editorWindow,
            runtime: runtime
        ) else {
            return nil
        }
        var staticTextValues: [String] = []
        for child in children {
            guard let childRole = role(of: child, runtime: runtime) else {
                return nil
            }
            guard childRole == (kAXStaticTextRole as String) else {
                continue
            }
            let valueRead: Swift.Result<AnyObject?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
                child,
                kAXValueAttribute as String,
                runtime: runtime
            )
            guard case .success(.some(let rawValue)) = valueRead,
                  let value = rawValue as? String, trimmed(value) != nil else {
                return nil
            }
            staticTextValues.append(exactPluginName == nil ? value.trimmingCharacters(in: .whitespacesAndNewlines) : value)
        }
        // A view-menu label such as "보기:" is direct header text but not the
        // plug-in display name. It is recognized structurally by its trailing
        // colon; the actual name is still read from a direct AXStaticText.
        let pluginCandidates = staticTextValues.filter { value in
            guard let label = trimmed(value) else { return false }
            return label != trackLabel && !label.hasSuffix(":")
        }
        guard pluginCandidates.count == 1, let pluginName = pluginCandidates.first,
              exactPluginName.map({ pluginName.utf8.elementsEqual($0.utf8) }) ?? true else {
            return nil
        }

        let identifierRead: Swift.Result<AnyObject?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
            editorWindow,
            kAXIdentifierAttribute as String,
            runtime: runtime
        )
        let observedWindowAXIdentifier: String?
        switch identifierRead {
        case .success(.none):
            observedWindowAXIdentifier = nil
        case .success(.some(let rawIdentifier)):
            guard let identifier = rawIdentifier as? String else {
                return nil
            }
            observedWindowAXIdentifier = trimmed(identifier)
        case .failure(let error) where error.isDefinitiveAbsence:
            observedWindowAXIdentifier = nil
        case .failure:
            return nil
        }

        return IdentityEvidence(
            pluginName: pluginName,
            pluginNameSource: .directWindowStaticText,
            windowTitle: expectedWindowTitle ?? trackLabel,
            directStaticTextValues: staticTextValues,
            observedWindowAXIdentifier: observedWindowAXIdentifier,
            // The measured AX fields are display/header evidence only. Do not
            // turn an AX identifier or display string into canonical AU identity.
            canonicalPluginIdentifier: nil
        )
    }

    private static func trimmed(_ value: String?) -> String? {
        guard let value else { return nil }
        let result = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }

    private static func colonStrippedParameterName(_ label: String) -> String {
        guard label.hasSuffix(":") else { return label }
        return String(label.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A role is a required part of every structural scan in this enumerator.
    /// Treat failed, absent, malformed, and empty reads alike: any of them
    /// leaves open the possibility that an unclassified node was a relevant
    /// table, cell, label, or control.
    private static func role(
        of element: AXUIElement,
        runtime: AXHelpers.Runtime
    ) -> String? {
        let roleRead: Swift.Result<AnyObject?, AXHelpers.AXStatusError> = AXHelpers.getAttributeResult(
            element,
            kAXRoleAttribute as String,
            runtime: runtime
        )
        guard case .success(.some(let rawRole)) = roleRead,
              let role = rawRole as? String,
              !role.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return role
    }

    /// Unlike `findAllDescendants`, this scan preserves AXChildren and AXRole
    /// failures. A partial traversal cannot prove that a cell has exactly one
    /// control, nor can it safely contribute a UI signature.
    private static func descendants(
        of element: AXUIElement,
        maxDepth: Int,
        allowRows: Bool = false,
        runtime: AXHelpers.Runtime
    ) -> [DescendantRead]? {
        var found: [DescendantRead] = []
        guard collectDescendants(
            of: element,
            maxDepth: maxDepth,
            runtime: runtime,
            into: &found
        ) else {
            return nil
        }
        // Only the editor scan spans rows. A nested row in a row or cell
        // scan would give its controls the enclosing row's parameter index.
        if !allowRows && found.contains(where: { $0.role == (kAXRowRole as String) }) {
            return nil
        }
        return found
    }

    private static func collectDescendants(
        of element: AXUIElement,
        maxDepth: Int,
        runtime: AXHelpers.Runtime,
        insideCell: Bool = false,
        into found: inout [DescendantRead]
    ) -> Bool {
        guard maxDepth > 0 else {
            // The depth limit bounds work; it does not prove that the subtree
            // ended. Refuse a truncated scan instead of silently hiding a
            // deeper label, control, cell, or competing table.
            switch AXHelpers.childrenResult(element, runtime: runtime) {
            case .success(let children):
                return children.isEmpty
            case .failure(let error) where error.isDefinitiveAbsence:
                return true
            case .failure:
                return false
            }
        }
        let children: [AXUIElement]
        switch AXHelpers.childrenResult(
            element,
            runtime: runtime
        ) {
        case .success(let observed):
            children = observed
        case .failure(let error) where error.isDefinitiveAbsence:
            return true
        case .failure:
            return false
        }
        for child in children {
            guard let childRole = role(of: child, runtime: runtime) else {
                return false
            }
            found.append(DescendantRead(element: child, role: childRole, insideCell: insideCell))
            guard collectDescendants(
                of: child,
                maxDepth: maxDepth - 1,
                runtime: runtime,
                insideCell: insideCell || childRole == (kAXCellRole as String),
                into: &found
            ) else {
                return false
            }
        }
        return true
    }

    private static func fingerprint<Value: Encodable>(_ value: Value) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value) else {
            // Every current input is finite strings/integers and encodable. If
            // that invariant changes, fail closed rather than aliasing a valid
            // manifest fingerprint to an invented fallback value.
            return "unencodable:\(UUID().uuidString)"
        }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private enum LabelRead {
        case values([String])
        case unreadable
    }

    private struct DescendantRead {
        let element: AXUIElement
        let role: String
        let insideCell: Bool
    }

    private struct CellContents {
        let labels: [String]
        let labelElements: [AXUIElement]
        let controls: [ControlObservation]
    }

    private struct ControlObservation {
        let element: AXUIElement
        let role: GenericParameterControlRole
        let valueIsReadable: Bool
        let observedRawValue: ObservedRawValue?
        let valueDescription: String?
        let valueIsSettable: Bool?
    }

    private struct PairedCandidate {
        let label: String
        let control: ControlObservation
    }

    private struct RowRead {
        let cells: [AXUIElement]
        let labels: [String]
        let labelElements: [AXUIElement]
        let controls: [ControlObservation]
        let pairedCandidates: [PairedCandidate]
        let physicalStructure: PhysicalRowStructure
    }

    private struct PhysicalRowStructure {
        let cells: [PhysicalCellStructure]
    }

    private struct PhysicalCellStructure {
        let cell: AXUIElement
        let labels: [AXUIElement]
        let labelValues: [String]
        let controls: [AXUIElement]
        let controlRoles: [GenericParameterControlRole]
    }

    private struct RowSignature: Encodable {
        let label: String?
        // No single label can identify an ambiguous row. Keep its ordered
        // evidence in the signature without changing ordinary row encodings.
        let ambiguousLabels: [String]?
        let controlRoles: [String]
        let refusalState: String
    }

    private struct UISignature: Encodable {
        let orderedRows: [RowSignature]
    }

    private struct ManifestFingerprintInput: Encodable {
        let provider: PluginParameterProvider
        let pluginName: String
        let buildFingerprint: String
        let uiSignatureFingerprint: String
        let parameters: [GenericPluginParameter]
        let approved: Bool
        let identityEvidence: IdentityEvidence
    }
}

private extension Array {
    var only: Element? {
        count == 1 ? self[0] : nil
    }
}

/// Convenience entry point for the manifest-only producer.
func enumerateControlsViewManifest(
    from editorWindow: AXUIElement,
    buildFingerprint: String,
    runtime: AXHelpers.Runtime = .production
) -> PluginCapabilityManifest? {
    ControlsViewParameterEnumerator.manifest(
        from: editorWindow,
        buildFingerprint: buildFingerprint,
        runtime: runtime
    )
}
