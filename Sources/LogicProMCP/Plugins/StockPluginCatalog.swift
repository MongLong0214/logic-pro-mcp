import Foundation

enum StockPluginTruthState: String, Codable, CaseIterable, Sendable {
    case verified
    case observed
    case manifested
    case inferred
    case unavailable
    case readbackMismatch = "readback_mismatch"
}

enum StockPluginType: String, Codable, Sendable {
    case effect
    case instrument
    case midiEffect = "midi_effect"
    case utility
    case metering
}

enum StockPluginSafeWriteCapability: String, Codable, Sendable {
    case none
    case insertOnly = "insert_only"
    case parameterWriteUnverified = "parameter_write_unverified"
    case parameterWriteReadback = "parameter_write_readback"
}

/// What live evidence establishes about a named control in Logic's Controls
/// view. This is deliberately independent of `availabilityState`: an observed
/// non-actuation is useful safety evidence, but it is never a write capability.
enum ControlsViewActuationState: String, Codable, Sendable, Equatable {
    case measuredNotActuable = "measured_not_actuable"
    case measuredNotAddressableByName = "measured_not_addressable_by_name"
    case unmeasured
}

struct StockPluginProvenance: Codable, Sendable, Equatable {
    let source: String
    let method: String
    let observedAt: String?
    let logicVersion: String?
    let locale: String?
    let sourcePath: String?
    let inferenceReason: String?
    let evidence: [String]

    enum CodingKeys: String, CodingKey {
        case source
        case method
        case observedAt = "observed_at"
        case logicVersion = "logic_version"
        case locale
        case sourcePath = "source_path"
        case inferenceReason = "inference_reason"
        case evidence
    }

    static func inferred(reason: String) -> Self {
        Self(
            source: "static_catalog",
            method: "logic_stock_plugin_schema",
            observedAt: nil,
            logicVersion: nil,
            locale: nil,
            sourcePath: nil,
            inferenceReason: reason,
            evidence: []
        )
    }

    static func unavailable(
        method: String,
        observedAt: String,
        logicVersion: String?,
        locale: String?,
        evidence: [String]
    ) -> Self {
        Self(
            source: "live_logic",
            method: method,
            observedAt: observedAt,
            logicVersion: logicVersion,
            locale: locale,
            sourcePath: nil,
            inferenceReason: nil,
            evidence: evidence
        )
    }

    static func manifested(
        sourcePath: String,
        method: String,
        observedAt: String,
        logicVersion: String?,
        locale: String,
        evidence: [String]
    ) -> Self {
        Self(
            source: "local_logic_app",
            method: method,
            observedAt: observedAt,
            logicVersion: logicVersion,
            locale: locale,
            sourcePath: sourcePath,
            inferenceReason: nil,
            evidence: evidence
        )
    }

    static func observed(
        method: String,
        observedAt: String,
        logicVersion: String?,
        locale: String?,
        evidence: [String]
    ) -> Self {
        Self(
            source: "live_logic",
            method: method,
            observedAt: observedAt,
            logicVersion: logicVersion,
            locale: locale,
            sourcePath: nil,
            inferenceReason: nil,
            evidence: evidence
        )
    }

    static func verified(
        source: String,
        method: String,
        observedAt: String,
        logicVersion: String?,
        locale: String?,
        evidence: [String]
    ) -> Self {
        Self(
            source: source,
            method: method,
            observedAt: observedAt,
            logicVersion: logicVersion,
            locale: locale,
            sourcePath: nil,
            inferenceReason: nil,
            evidence: evidence
        )
    }

    static func readbackMismatch(
        observedAt: String,
        logicVersion: String?,
        locale: String?,
        evidence: [String]
    ) -> Self {
        Self(
            source: "live_logic",
            method: "ax_insert_readback",
            observedAt: observedAt,
            logicVersion: logicVersion,
            locale: locale,
            sourcePath: nil,
            inferenceReason: nil,
            evidence: evidence
        )
    }
}

struct StockPluginValueRange: Codable, Sendable, Equatable {
    let min: Double
    let max: Double
    let defaultValue: Double?

    enum CodingKeys: String, CodingKey {
        case min
        case max
        case defaultValue = "default_value"
    }
}

struct StockPluginParameterMetadata: Codable, Sendable, Equatable {
    let id: String
    let displayName: String
    let unit: String?
    /// Every unit callers may request. `unit` remains the canonical/raw unit
    /// for compatibility; this list adds display units when a control can only
    /// be verified through Logic's own rendering.
    let acceptedUnits: [String]?
    let valueRange: StockPluginValueRange?
    let writeMethod: String?
    let readbackMethod: String?
    /// A read can expose an AX index while the parameter's engineering unit
    /// remains useful to discovery or a separately qualified writer.
    let readbackUnit: String?
    /// Exact measured titles of a two-choice Controls-view radio row.
    let readbackOffTitle: String?
    let readbackOnTitle: String?
    /// Measured selected AXValue strings for a read-only popup observation.
    let readbackChoices: [String]?
    /// Tolerance (in the parameter's own unit) for a verified write/readback
    /// round-trip: |observed - requested| <= tolerance ⇒ State A. nil when the
    /// parameter declares no verified write path (display/readback methods nil).
    let tolerance: Double?
    /// AX `AXDescription` string that uniquely identifies this parameter's
    /// control inside the live plugin window. Compressor `threshold` and the
    /// named Channel EQ catalog entries carry description matchers; other
    /// parameters without one stay write-unsupported. nil ⇒ not
    /// AX-addressable by description.
    let axDescription: String?
    /// The Controls-view AXRow label for parameters whose name lives beside
    /// their control rather than on it. nil means this catalog item has no
    /// measured Controls-view row address.
    let controlsViewRowLabel: String?
    /// The observed Controls-view control role. This records an addressing
    /// fact even for roles that have deliberately not been qualified to write.
    let controlsViewControlRole: String?
    /// The Controls-view role's explicit write qualification. In particular,
    /// `measured_not_actuable` means its refusal must take precedence over the
    /// generic missing-write/readback capability response.
    let controlsViewActuationState: ControlsViewActuationState?
    /// A separately measured editor-view slider description that authenticates
    /// the Compressor window before this parameter switches it into Controls
    /// view. It is not the parameter's control locator.
    let editorWindowAnchorAXDescription: String?
    let availabilityState: StockPluginTruthState
    let provenance: StockPluginProvenance

    enum CodingKeys: String, CodingKey {
        case id
        case displayName = "display_name"
        case unit
        case acceptedUnits = "accepted_units"
        case valueRange = "value_range"
        case writeMethod = "write_method"
        case readbackMethod = "readback_method"
        case readbackUnit = "readback_unit"
        case readbackOffTitle = "readback_off_title"
        case readbackOnTitle = "readback_on_title"
        case readbackChoices = "readback_choices"
        case tolerance
        case axDescription = "ax_description"
        case controlsViewRowLabel = "controls_view_row_label"
        case controlsViewControlRole = "controls_view_control_role"
        case controlsViewActuationState = "controls_view_actuation_state"
        case editorWindowAnchorAXDescription = "editor_window_anchor_ax_description"
        case availabilityState = "availability_state"
        case provenance
    }

    init(
        id: String,
        displayName: String,
        unit: String?,
        acceptedUnits: [String]? = nil,
        valueRange: StockPluginValueRange?,
        writeMethod: String?,
        readbackMethod: String?,
        readbackUnit: String? = nil,
        readbackOffTitle: String? = nil,
        readbackOnTitle: String? = nil,
        readbackChoices: [String]? = nil,
        tolerance: Double? = nil,
        axDescription: String? = nil,
        controlsViewRowLabel: String? = nil,
        controlsViewControlRole: String? = nil,
        controlsViewActuationState: ControlsViewActuationState? = nil,
        editorWindowAnchorAXDescription: String? = nil,
        availabilityState: StockPluginTruthState,
        provenance: StockPluginProvenance
    ) {
        self.id = id
        self.displayName = displayName
        self.unit = unit
        self.acceptedUnits = acceptedUnits
        self.valueRange = valueRange
        self.writeMethod = writeMethod
        self.readbackMethod = readbackMethod
        self.readbackUnit = readbackUnit
        self.readbackOffTitle = readbackOffTitle
        self.readbackOnTitle = readbackOnTitle
        self.readbackChoices = readbackChoices
        self.tolerance = tolerance
        self.axDescription = axDescription
        self.controlsViewRowLabel = controlsViewRowLabel
        self.controlsViewControlRole = controlsViewControlRole
        self.controlsViewActuationState = controlsViewActuationState
        self.editorWindowAnchorAXDescription = editorWindowAnchorAXDescription
        self.availabilityState = availabilityState
        self.provenance = provenance
    }
}

struct StockPluginInsertPath: Codable, Sendable, Equatable {
    let path: [String]
    let availabilityState: StockPluginTruthState
    let provenance: StockPluginProvenance

    enum CodingKeys: String, CodingKey {
        case path
        case availabilityState = "availability_state"
        case provenance
    }
}

struct StockPluginSlotSupport: Codable, Sendable, Equatable {
    let audio: Bool
    let instrument: Bool
    let midiFX: Bool
    let aux: Bool
    let stereo: Bool?
    let mono: Bool?

    enum CodingKeys: String, CodingKey {
        case audio
        case instrument
        case midiFX = "midi_fx"
        case aux
        case stereo
        case mono
    }

    init(audio: Bool, instrument: Bool, midiFX: Bool, aux: Bool, stereo: Bool? = nil, mono: Bool? = nil) {
        self.audio = audio
        self.instrument = instrument
        self.midiFX = midiFX
        self.aux = aux
        self.stereo = stereo
        self.mono = mono
    }
}

struct StockPluginCatalogEntry: Codable, Sendable, Equatable {
    let id: String
    let displayName: String
    let type: StockPluginType
    let category: String
    let availabilityState: StockPluginTruthState
    let provenance: StockPluginProvenance
    let insertPaths: [StockPluginInsertPath]
    let slotSupport: StockPluginSlotSupport
    /// At most `StockPluginCatalog.maxFactoryPresetNames` distinct names, sorted. The whole set,
    /// with each preset's category subfolder, is `factory_presets` on `logic://stock-plugins/{id}`.
    let knownPresets: [String]
    /// True whenever `knownPresets` is not every preset the catalog holds: the name cap cut it, or
    /// a folder walk stopped before it finished. A list is never cut without saying so.
    let knownPresetsTruncated: Bool
    /// How many distinct preset names the catalog holds. Nil only when a folder walk stopped before
    /// it finished, because then the total is not known -- it is not zero.
    let knownPresetsTotal: Int?
    let parameters: [StockPluginParameterMetadata]
    let safeWriteCapabilities: StockPluginSafeWriteCapability
    let limitations: [String]

    enum CodingKeys: String, CodingKey {
        case id
        case displayName = "display_name"
        case type
        case category
        case availabilityState = "availability_state"
        case provenance
        case insertPaths = "insert_paths"
        case slotSupport = "slot_support"
        case knownPresets = "known_presets"
        case knownPresetsTruncated = "known_presets_truncated"
        case knownPresetsTotal = "known_presets_total"
        case parameters
        case safeWriteCapabilities = "safe_write_capabilities"
        case limitations
    }

    /// Written out rather than synthesized for one field: synthesized encoding drops a nil
    /// `knownPresetsTotal`, and the capabilities resource promises `known_presets_total` is
    /// present and null when a walk stopped. Every other field encodes as synthesis would.
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(displayName, forKey: .displayName)
        try container.encode(type, forKey: .type)
        try container.encode(category, forKey: .category)
        try container.encode(availabilityState, forKey: .availabilityState)
        try container.encode(provenance, forKey: .provenance)
        try container.encode(insertPaths, forKey: .insertPaths)
        try container.encode(slotSupport, forKey: .slotSupport)
        try container.encode(knownPresets, forKey: .knownPresets)
        try container.encode(knownPresetsTruncated, forKey: .knownPresetsTruncated)
        if let knownPresetsTotal {
            try container.encode(knownPresetsTotal, forKey: .knownPresetsTotal)
        } else {
            try container.encodeNil(forKey: .knownPresetsTotal)
        }
        try container.encode(parameters, forKey: .parameters)
        try container.encode(safeWriteCapabilities, forKey: .safeWriteCapabilities)
        try container.encode(limitations, forKey: .limitations)
    }

    /// The memberwise shape callers already use, plus the two truncation fields. A list that is not
    /// truncated is its own total, so `knownPresetsTotal` is read only when it is.
    init(
        id: String,
        displayName: String,
        type: StockPluginType,
        category: String,
        availabilityState: StockPluginTruthState,
        provenance: StockPluginProvenance,
        insertPaths: [StockPluginInsertPath],
        slotSupport: StockPluginSlotSupport,
        knownPresets: [String],
        knownPresetsTruncated: Bool = false,
        knownPresetsTotal: Int? = nil,
        parameters: [StockPluginParameterMetadata],
        safeWriteCapabilities: StockPluginSafeWriteCapability,
        limitations: [String]
    ) {
        self.id = id
        self.displayName = displayName
        self.type = type
        self.category = category
        self.availabilityState = availabilityState
        self.provenance = provenance
        self.insertPaths = insertPaths
        self.slotSupport = slotSupport
        self.knownPresets = knownPresets
        self.knownPresetsTruncated = knownPresetsTruncated
        self.knownPresetsTotal = knownPresetsTruncated ? knownPresetsTotal : knownPresets.count
        self.parameters = parameters
        self.safeWriteCapabilities = safeWriteCapabilities
        self.limitations = limitations
    }
}

struct StockPluginValidationIssue: Codable, Sendable, Equatable {
    let code: String
    let path: String
    let message: String
}

struct StockPluginValidationResult: Codable, Sendable, Equatable {
    let isValid: Bool
    let issues: [StockPluginValidationIssue]

    enum CodingKeys: String, CodingKey {
        case isValid = "is_valid"
        case issues
    }
}

struct StockPluginCatalogSnapshot: Codable, Sendable, Equatable {
    let schemaVersion: Int
    let generatedAt: String
    let logicVersion: String?
    let locale: String
    let catalogSource: String
    let pluginCount: Int
    let validation: StockPluginValidationResult
    let entries: [StockPluginCatalogEntry]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case generatedAt = "generated_at"
        case logicVersion = "logic_version"
        case locale
        case catalogSource = "catalog_source"
        case pluginCount = "plugin_count"
        case validation
        case entries
    }
}

/// Per-plugin evidence harvested from the local Logic Pro installation.
/// Presence of a factory "Plug-In Settings/<Display Name>" folder is positive,
/// plugin-specific evidence (`manifested`). Absence of a folder is NOT
/// evidence of absence — several real plugins ship presets elsewhere — so the
/// probe only ever upgrades entries and never produces `unavailable`.
struct StockPluginLocalManifest: Sendable, Equatable {
    /// The first factory folder found, in `factorySettingsRoots` order. What provenance cites.
    let sourcePath: String
    /// Every preset under this plug-in's folder in every root, at every depth.
    let presets: [StockPluginFactoryPreset]
    /// False when a folder walk stopped before it finished -- the entry cap was reached, a
    /// subfolder could not be read, or the folder could not be listed. `presets` is then a lower
    /// bound, and an entry built from it says so.
    let scanComplete: Bool

    init(sourcePath: String, presets: [StockPluginFactoryPreset], scanComplete: Bool = true) {
        self.sourcePath = sourcePath
        self.presets = presets
        self.scanComplete = scanComplete
    }

    /// Presets filed at the top level of `sourcePath`, the shape a fixture writes.
    init(sourcePath: String, presetNames: [String]) {
        self.init(
            sourcePath: sourcePath,
            presets: presetNames.map { StockPluginFactoryPreset(name: $0, category: nil, folder: sourcePath) }
        )
    }

    /// Distinct preset names, sorted. Two subfolders may each ship a preset of the same name.
    var presetNames: [String] { Array(Set(presets.map(\.name))).sorted() }
}

/// One factory `.pst` file. `category` is the subfolder path between the plug-in's folder and the
/// file ("01 Synth Leads"), nil at the top level; whether Logic localizes it is not measured.
/// `folder` is the plug-in folder it was read from, because the same plug-in can have a folder
/// under more than one root.
struct StockPluginFactoryPreset: Codable, Sendable, Equatable, Hashable {
    let name: String
    let category: String?
    let folder: String
}

struct StockPluginCensus: Sendable, Equatable {
    let observedAt: String
    let logicVersion: String?
    let locale: String
    let logicAppPath: String?
    let verifiedPluginIDs: Set<String>
    let observedPluginIDs: Set<String>
    let readbackMismatchPluginIDs: Set<String>
    let unavailablePluginIDs: Set<String>
    let localManifests: [String: StockPluginLocalManifest]

    init(
        observedAt: String,
        logicVersion: String?,
        locale: String,
        logicAppPath: String?,
        verifiedPluginIDs: Set<String> = [],
        observedPluginIDs: Set<String> = [],
        readbackMismatchPluginIDs: Set<String> = [],
        unavailablePluginIDs: Set<String> = [],
        localManifests: [String: StockPluginLocalManifest] = [:]
    ) {
        self.observedAt = observedAt
        self.logicVersion = logicVersion
        self.locale = locale
        self.logicAppPath = logicAppPath
        self.verifiedPluginIDs = verifiedPluginIDs
        self.observedPluginIDs = observedPluginIDs
        self.readbackMismatchPluginIDs = readbackMismatchPluginIDs
        self.unavailablePluginIDs = unavailablePluginIDs
        self.localManifests = localManifests
    }

    static func production(now: Date = Date()) -> Self {
        let observedAt = ISO8601DateFormatter.cacheFormatter.string(from: now)
        let appPath = LogicProTarget.preferredInstalledApplicationPath()
        let appPresent = FileManager.default.fileExists(atPath: appPath)
        let bundle = appPresent ? Bundle(path: appPath) : nil
        let version = bundle?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        return Self(
            observedAt: observedAt,
            logicVersion: version,
            locale: Locale.current.identifier,
            logicAppPath: appPresent ? appPath : nil,
            localManifests: appPresent ? StockPluginCatalog.probeLocalManifests(appPath: appPath) : [:]
        )
    }

    static func deterministic() -> Self {
        Self(
            observedAt: "2026-06-09T00:00:00.000Z",
            logicVersion: nil,
            locale: "en_US",
            logicAppPath: nil
        )
    }
}

enum StockPluginCatalogValidator {
    static func validate(_ entries: [StockPluginCatalogEntry]) -> StockPluginValidationResult {
        var issues: [StockPluginValidationIssue] = []
        var seen = Set<String>()

        for (index, entry) in entries.enumerated() {
            let base = "entries[\(index)]"
            if entry.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append(issue("missing_id", base, "plugin entry id is required"))
            } else if entry.id.range(of: Self.idPattern, options: .regularExpression) == nil {
                issues.append(issue("invalid_id_format", "\(base).id", "plugin id \(entry.id) must match \(Self.idPattern)"))
            }
            if !seen.insert(entry.id).inserted {
                issues.append(issue("duplicate_id", "\(base).id", "duplicate plugin id \(entry.id)"))
            }
            validateProvenance(
                entry.provenance,
                state: entry.availabilityState,
                path: "\(base).provenance",
                issues: &issues
            )
            if entry.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                issues.append(issue("missing_display_name", "\(base).display_name", "display name is required"))
            }
            if entry.insertPaths.isEmpty && entry.availabilityState != .unavailable {
                issues.append(issue("missing_insert_path", "\(base).insert_paths", "available entries need insert path hints"))
            }
            if !entry.knownPresets.isEmpty && !hasPresetProvenance(entry.provenance) {
                issues.append(issue(
                    "presets_missing_provenance",
                    "\(base).known_presets",
                    "known presets require preset-name evidence in provenance"
                ))
            }
            for (pathIndex, insertPath) in entry.insertPaths.enumerated() {
                if insertPath.path.isEmpty || insertPath.path.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                    issues.append(issue(
                        "invalid_insert_path",
                        "\(base).insert_paths[\(pathIndex)].path",
                        "insert path segments must be non-empty"
                    ))
                }
                validateProvenance(
                    insertPath.provenance,
                    state: insertPath.availabilityState,
                    path: "\(base).insert_paths[\(pathIndex)].provenance",
                    issues: &issues
                )
            }
            var seenParameterIDs = Set<String>()
            for (paramIndex, parameter) in entry.parameters.enumerated() {
                if !seenParameterIDs.insert(parameter.id).inserted {
                    issues.append(issue(
                        "duplicate_parameter_id",
                        "\(base).parameters[\(paramIndex)].id",
                        "duplicate parameter id \(parameter.id)"
                    ))
                }
                if let range = parameter.valueRange {
                    if range.min > range.max {
                        issues.append(issue(
                            "invalid_value_range",
                            "\(base).parameters[\(paramIndex)].value_range",
                            "min must be <= max"
                        ))
                    } else if let def = range.defaultValue, def < range.min || def > range.max {
                        issues.append(issue(
                            "invalid_value_range",
                            "\(base).parameters[\(paramIndex)].value_range",
                            "default_value must sit within [min, max]"
                        ))
                    }
                }
                validateProvenance(
                    parameter.provenance,
                    state: parameter.availabilityState,
                    path: "\(base).parameters[\(paramIndex)].provenance",
                    issues: &issues
                )
                if parameter.availabilityState == .verified {
                    if parameter.readbackMethod?.isEmpty ?? true {
                        issues.append(issue(
                            "verified_parameter_missing_readback",
                            "\(base).parameters[\(paramIndex)]",
                            "verified parameters require a readback method"
                        ))
                    } else if !hasVerifiedParameterWriteObservation(parameter) {
                        issues.append(issue(
                            "verified_parameter_missing_write_observation",
                            "\(base).parameters[\(paramIndex)]",
                            "verified parameter evidence must parse operation=<one of the registry's verified parameter writes>, write_method=<declared method>, and reciprocal observed_transition=<from>-><to> records"
                        ))
                    }
                }
            }
        }
        return StockPluginValidationResult(isValid: issues.isEmpty, issues: issues)
    }

    static let idPattern = "^logic\\.stock\\.(effect|instrument|midi_fx)\\.[a-z0-9_]+$"

    private static func hasPresetProvenance(_ provenance: StockPluginProvenance) -> Bool {
        provenance.evidence.contains("factory_preset_filenames") ||
            provenance.evidence.contains("preset_names_observed")
    }

    /// Verified parameter evidence is deliberately structured rather than a
    /// reassuring free-form token. A verifier can check the named public
    /// operation, bind the observation to this parameter's declared write
    /// method, and require a measured transition plus its reverse. This proves
    /// bidirectional actuation without pretending the catalog can inspect a
    /// live artifact path at validation time.
    private static func hasVerifiedParameterWriteObservation(_ parameter: StockPluginParameterMetadata) -> Bool {
        guard let declaredWriteMethod = parameter.writeMethod,
              !declaredWriteMethod.isEmpty else {
            return false
        }
        let parsed = VerifiedParameterEvidence.parse(parameter.provenance.evidence)
        guard !parsed.operations.isDisjoint(with: verifiedParameterWriteOperations),
              parsed.writeMethods.contains(declaredWriteMethod) else {
            return false
        }
        return parsed.transitions.contains { transition in
            // Reciprocity cannot witness a value outside this parameter's declared domain.
            if let range = parameter.valueRange,
               !(transition.from >= range.min && transition.from <= range.max &&
                 transition.to >= range.min && transition.to <= range.max) {
                return false
            }
            return transition.from != transition.to && parsed.transitions.contains(
                VerifiedParameterEvidence.Transition(
                    from: transition.to,
                    to: transition.from
                )
            )
        }
    }

    /// The public operations whose evidence can support a `.verified` parameter,
    /// DERIVED from the registry rather than listed here.
    ///
    /// This check used to name one operation, `logic_plugins.set_param_verified`, because when it
    /// was written that was the only verified parameter write the product had. ADR-013 shipped a
    /// second — `set_eq_band_verified` — and the hardcoded name did not notice: eighteen Channel EQ
    /// parameters with a measured reciprocal round trip were refused for naming the wrong operation,
    /// not for missing evidence. A gate that restates a set the registry already declares goes
    /// stale exactly when the product grows, which is the moment it most needs to be right.
    ///
    /// The criterion is what makes an operation able to witness a parameter write at all: it is a
    /// plug-in operation, its contract requires a readback rather than trusting the write, and it
    /// carries a `value` and a `unit` — which is what separates a parameter write from
    /// `insert_verified`, which is `readbackRequired` too and writes no parameter. Evidence spells
    /// these ids with the tool's public `logic_` prefix, so that is what comes back.
    static var verifiedParameterWriteOperations: Set<String> {
        var operations = Set<String>()
        for spec in OperationRegistry.specs where spec.id.rawValue.hasPrefix("plugins.") {
            guard spec.verification == .readbackRequired,
                  spec.allowedParams.contains("value"),
                  spec.allowedParams.contains("unit") else { continue }
            operations.insert("logic_" + spec.id.rawValue)
        }
        return operations
    }

    private struct VerifiedParameterEvidence {
        struct Transition: Hashable {
            let from: Double
            let to: Double
        }

        var operations = Set<String>()
        var writeMethods = Set<String>()
        var transitions = Set<Transition>()

        static func parse(_ records: [String]) -> Self {
            var parsed = Self()
            for record in records {
                let pieces = record.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard pieces.count == 2 else { continue }
                let key = String(pieces[0])
                let value = String(pieces[1])
                guard !value.isEmpty else { continue }
                switch key {
                case "operation":
                    parsed.operations.insert(value)
                case "write_method":
                    parsed.writeMethods.insert(value)
                case "observed_transition":
                    let endpoints = value.split(separator: "->", maxSplits: 1, omittingEmptySubsequences: false)
                    guard endpoints.count == 2,
                          let from = Double(endpoints[0]),
                          let to = Double(endpoints[1]),
                          from.isFinite,
                          to.isFinite else {
                        continue
                    }
                    parsed.transitions.insert(Transition(from: from, to: to))
                default:
                    continue
                }
            }
            return parsed
        }
    }

    private static func validateProvenance(
        _ provenance: StockPluginProvenance,
        state: StockPluginTruthState,
        path: String,
        issues: inout [StockPluginValidationIssue]
    ) {
        switch state {
        case .verified:
            if provenance.source.isEmpty ||
                provenance.method.isEmpty ||
                (provenance.observedAt?.isEmpty ?? true) ||
                provenance.evidence.isEmpty {
                issues.append(issue(
                    "verified_missing_provenance",
                    path,
                    "verified state requires source, method, observed_at, and evidence"
                ))
            }
        case .readbackMismatch:
            if provenance.source.isEmpty ||
                provenance.method.isEmpty ||
                (provenance.observedAt?.isEmpty ?? true) ||
                provenance.evidence.isEmpty {
                issues.append(issue(
                    "mismatch_missing_provenance",
                    path,
                    "readback_mismatch state requires source, method, observed_at, and evidence"
                ))
            }
        case .observed, .manifested, .unavailable:
            if provenance.source.isEmpty ||
                provenance.method.isEmpty ||
                (provenance.observedAt?.isEmpty ?? true) {
                issues.append(issue(
                    "observed_missing_provenance",
                    path,
                    "\(state.rawValue) state requires source, method, and observed_at"
                ))
            }
            if state == .manifested, provenance.sourcePath?.isEmpty ?? true {
                issues.append(issue(
                    "manifested_missing_source_path",
                    path,
                    "manifested state requires the probed source_path"
                ))
            }
            if state == .unavailable, provenance.evidence.isEmpty {
                issues.append(issue(
                    "unavailable_missing_evidence",
                    path,
                    "unavailable state requires absence evidence"
                ))
            }
        case .inferred:
            if provenance.inferenceReason?.isEmpty ?? true {
                issues.append(issue(
                    "inferred_missing_reason",
                    path,
                    "inferred state requires inference_reason"
                ))
            }
        }
    }

    private static func issue(_ code: String, _ path: String, _ message: String) -> StockPluginValidationIssue {
        StockPluginValidationIssue(code: code, path: path, message: message)
    }
}

enum StockPluginCatalog {
    /// Process-wide production snapshot. The census probe (app bundle check +
    /// per-plugin factory settings folders) runs once; resources then serve a
    /// stable, cache-friendly payload with a constant `generated_at`.
    static let productionCensus: StockPluginCensus = .production()
    static let productionSnapshot: StockPluginCatalogSnapshot = defaultSnapshot(census: productionCensus)

    /// Cap on factory preset names surfaced per entry, keeping the list
    /// resource payload bounded. An entry the cap cuts says so in
    /// `known_presets_truncated` and `known_presets_total`, and the detail
    /// resource carries every preset as `factory_presets`.
    static let maxFactoryPresetNames = 12
    /// Entries one folder walk visits -- files and category subfolders both. The largest folder
    /// measured on Logic 12.3 (6674), Pedalboard in the shared root, holds 348 presets in 29
    /// subfolders.
    static let maxFactoryPresetDirectoryEntries = 4_096

    static func defaultSnapshot(census: StockPluginCensus) -> StockPluginCatalogSnapshot {
        let entries = seeds
            .map { buildEntry(seed: $0, census: census) }
            .sorted { $0.id < $1.id }
        let conflicts = censusConflicts(census)
        let entryValidation = StockPluginCatalogValidator.validate(entries)
        let validation = StockPluginValidationResult(
            isValid: entryValidation.isValid && conflicts.isEmpty,
            issues: conflicts + entryValidation.issues
        )
        return StockPluginCatalogSnapshot(
            schemaVersion: 1,
            generatedAt: census.observedAt,
            logicVersion: census.logicVersion,
            locale: census.locale,
            catalogSource: census.logicAppPath == nil ? "static_catalog" : "static_catalog+local_logic_app",
            pluginCount: entries.count,
            validation: validation,
            entries: entries
        )
    }

    /// Contradictory live evidence for the same plugin must fail loudly, not
    /// be resolved by precedence alone: a plugin cannot be both verified and
    /// readback-mismatched, nor absent yet seen live.
    static func censusConflicts(_ census: StockPluginCensus) -> [StockPluginValidationIssue] {
        let contradictions: [(String, Set<String>, String, Set<String>)] = [
            ("verified", census.verifiedPluginIDs, "readback_mismatch", census.readbackMismatchPluginIDs),
            ("verified", census.verifiedPluginIDs, "unavailable", census.unavailablePluginIDs),
            ("observed", census.observedPluginIDs, "unavailable", census.unavailablePluginIDs),
            ("readback_mismatch", census.readbackMismatchPluginIDs, "unavailable", census.unavailablePluginIDs),
        ]
        var issues: [StockPluginValidationIssue] = []
        for (leftName, left, rightName, right) in contradictions {
            for id in left.intersection(right).sorted() {
                issues.append(StockPluginValidationIssue(
                    code: "census_conflict",
                    path: "census.\(id)",
                    message: "census claims both \(leftName) and \(rightName) for \(id)"
                ))
            }
        }
        return issues
    }

    static func entry(id: String, snapshot: StockPluginCatalogSnapshot = productionSnapshot) -> StockPluginCatalogEntry? {
        snapshot.entries.first { $0.id == id }
    }

    /// Every factory preset the catalog holds for `id`, uncapped: `known_presets` is the first
    /// `maxFactoryPresetNames` of these names. Resolved the way the entry is, so a state that
    /// carries no presets (`readback_mismatch`, `unavailable`, `inferred`) carries none here.
    static func factoryPresets(
        id: String,
        census: StockPluginCensus = productionCensus
    ) -> [StockPluginFactoryPreset] {
        guard seeds.contains(where: { $0.id == id }) else { return [] }
        return resolve(seedID: id, census: census).presets
    }

    static func search(query: String, snapshot: StockPluginCatalogSnapshot = productionSnapshot) -> [StockPluginCatalogEntry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return snapshot.entries }
        return snapshot.entries.filter { entry in
            entry.id.lowercased().contains(q) ||
                entry.displayName.lowercased().contains(q) ||
                entry.category.lowercased().contains(q) ||
                entry.type.rawValue.contains(q) ||
                entry.limitations.joined(separator: " ").lowercased().contains(q)
        }
    }

    static func capabilities(snapshot: StockPluginCatalogSnapshot = productionSnapshot) -> [String: Any] {
        [
            "schema_version": snapshot.schemaVersion,
            "generated_at": snapshot.generatedAt,
            "logic_version": snapshot.logicVersion ?? NSNull(),
            "catalog_source": snapshot.catalogSource,
            "truth_labels": StockPluginTruthState.allCases.map(\.rawValue),
            "production_reachable_states": [
                StockPluginTruthState.inferred.rawValue,
                StockPluginTruthState.manifested.rawValue,
            ],
            "census_injectable_states": [
                StockPluginTruthState.verified.rawValue,
                StockPluginTruthState.observed.rawValue,
                StockPluginTruthState.readbackMismatch.rawValue,
                StockPluginTruthState.unavailable.rawValue,
            ],
            "state_semantics": [
                "verified": "live insert/readback evidence on this machine",
                "observed": "seen in a live Logic session without full readback",
                "manifested": "per-plugin factory metadata found in the local Logic installation",
                "inferred": "documented stock identity only; verify against the live menu",
                "unavailable": "a live census recorded this plugin as absent",
                "readback_mismatch": "live readback returned a different identity than expected",
            ],
            "id_namespaces": [
                "logic.stock.effect.*",
                "logic.stock.instrument.*",
                "logic.stock.midi_fx.*",
            ],
            "preset_name_cap": maxFactoryPresetNames,
            "preset_directory_entry_scan_cap": maxFactoryPresetDirectoryEntries,
            "preset_truncation": "known_presets_truncated is true whenever known_presets is not every preset: the name cap cut it or a folder walk stopped. known_presets_total counts distinct names and is null only when a walk stopped. logic://stock-plugins/{id} carries every preset as factory_presets, with its category subfolder.",
            "safe_write_capabilities": [
                StockPluginSafeWriteCapability.none.rawValue,
                StockPluginSafeWriteCapability.insertOnly.rawValue,
                StockPluginSafeWriteCapability.parameterWriteUnverified.rawValue,
                StockPluginSafeWriteCapability.parameterWriteReadback.rawValue,
            ],
            "resources": [
                "logic://stock-plugins",
                "logic://stock-plugins/{id}",
                "logic://stock-plugins/search?query={query}",
                "logic://stock-plugins/census",
                "logic://stock-plugins/capabilities",
            ],
            "catalog_entry_fields": [
                "id",
                "display_name",
                "type",
                "category",
                "availability_state",
                "provenance",
                "insert_paths",
                "slot_support",
                "known_presets",
                "known_presets_truncated",
                "known_presets_total",
                "parameters",
                "safe_write_capabilities",
                "limitations",
            ],
            "write_side_behavior": "unchanged; discovery resources are read-only",
            "validation": [
                "is_valid": snapshot.validation.isValid,
                "issue_count": snapshot.validation.issues.count,
            ],
        ]
    }

    // MARK: - Local installation probe

    static let sharedFactorySettingsRoot = "/Library/Application Support/Logic/Plug-In Settings"

    /// Factory plug-in settings roots, in the order provenance prefers them. The two bundle roots
    /// are authoritative for the installed Logic version -- `Plug-In Settings Internal` holds
    /// folders the other does not, Studio Piano's among them -- and the shared Application
    /// Support root holds content installed via additional-content downloads. Every root is read:
    /// a plug-in whose folder exists under two roots carries the presets of both.
    static func factorySettingsRoots(appPath: String, sharedRoot: String = sharedFactorySettingsRoot) -> [String] {
        [
            appPath + "/Contents/Resources/Plug-In Settings",
            appPath + "/Contents/Resources/Plug-In Settings Internal",
            sharedRoot,
        ]
    }

    static func probeLocalManifests(
        appPath: String,
        sharedRoot: String = sharedFactorySettingsRoot,
        fileManager fm: FileManager = .default,
        maxDirectoryEntries: Int = maxFactoryPresetDirectoryEntries
    ) -> [String: StockPluginLocalManifest] {
        let roots = factorySettingsRoots(appPath: appPath, sharedRoot: sharedRoot)
        var result: [String: StockPluginLocalManifest] = [:]
        for seed in seeds {
            // POSIX paths cannot contain "/" in a single component, so names
            // like "I/O" have no probeable folder; skip rather than letting
            // the separator silently change the probed directory.
            guard !seed.name.contains("/") else { continue }
            var sourcePath: String?
            var presets: [StockPluginFactoryPreset] = []
            var complete = true
            for root in roots {
                let folder = root + "/" + seed.name
                var isDirectory: ObjCBool = false
                guard fm.fileExists(atPath: folder, isDirectory: &isDirectory), isDirectory.boolValue else { continue }
                if sourcePath == nil { sourcePath = folder }
                let walk = factoryPresets(in: folder, fileManager: fm, maxDirectoryEntries: maxDirectoryEntries)
                presets += walk.presets
                complete = complete && walk.complete
            }
            if let sourcePath {
                result[seed.id] = StockPluginLocalManifest(sourcePath: sourcePath, presets: presets, scanComplete: complete)
            }
        }
        return result
    }

    /// Every `.pst` under `folder`, at every depth. Apple files most factory presets in category
    /// subfolders ("01 Synth Leads"); reading the top level alone found 2 of the 257 ES2 ships.
    /// The walk visits at most `maxDirectoryEntries` entries and says whether it finished, so a
    /// partial list is reported as partial rather than as the whole.
    static func factoryPresets(
        in folder: String,
        fileManager: FileManager = .default,
        maxDirectoryEntries: Int = maxFactoryPresetDirectoryEntries
    ) -> (presets: [StockPluginFactoryPreset], complete: Bool) {
        guard maxDirectoryEntries > 0 else { return ([], false) }
        let unreadable = UnreadableEntryFlag()
        guard let enumerator = fileManager.enumerator(
            at: URL(fileURLWithPath: folder, isDirectory: true),
            includingPropertiesForKeys: nil,
            options: [],
            errorHandler: { _, _ in
                unreadable.raise()
                return true
            }
        ) else {
            return ([], false)
        }

        var scanned = 0
        var presets: [StockPluginFactoryPreset] = []
        for case let url as URL in enumerator {
            guard scanned < maxDirectoryEntries else { return (sortedPresets(presets), false) }
            scanned += 1
            let filename = url.lastPathComponent
            guard filename.hasSuffix(".pst"), !url.hasDirectoryPath else { continue }
            // `level` counts from 1 at the top of `folder`, so the components between the folder
            // and the file are the last `level - 1` directories -- read from the enumerator rather
            // than by stripping a prefix, which a /var -> /private/var resolution would defeat.
            let directories = url.deletingLastPathComponent().pathComponents.suffix(max(enumerator.level - 1, 0))
            presets.append(StockPluginFactoryPreset(
                name: String(filename.dropLast(4)),
                category: directories.isEmpty ? nil : directories.joined(separator: "/"),
                folder: folder
            ))
        }
        return (sortedPresets(presets), !unreadable.isRaised)
    }

    private static func sortedPresets(_ presets: [StockPluginFactoryPreset]) -> [StockPluginFactoryPreset] {
        presets.sorted {
            ($0.name, $0.category ?? "", $0.folder) < ($1.name, $1.category ?? "", $1.folder)
        }
    }

    /// Set by the enumerator's error handler, which Foundation may call off the walking thread.
    private final class UnreadableEntryFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var raised = false
        func raise() { lock.withLock { raised = true } }
        var isRaised: Bool { lock.withLock { raised } }
    }

    /// Folder names that are neither a seed's display name nor a key of
    /// `factorySettingsFolderExclusions`. Empty is the invariant.
    static func unaccountedFactorySettingsFolders(_ folderNames: some Sequence<String>) -> [String] {
        let seedNames = Set(seeds.map(\.name))
        return Set(folderNames)
            .filter { !seedNames.contains($0) && factorySettingsFolderExclusions[$0] == nil }
            .sorted()
    }

    /// The same question asked of the directories under `roots`. A root that does not exist
    /// contributes nothing; one that exists and cannot be listed throws, because a root nobody
    /// could read is not a root with nothing unaccounted in it.
    ///
    /// Over the three real roots, `factorySettingsRoots(appPath:)` of the installed Logic, this is
    /// checked by `StockPluginFactoryPresetTests/hostFactorySettingsFoldersAreAccountedFor()` on a
    /// host that has the shared root; CI has none, so there it is skipped.
    static func unaccountedFactorySettingsFolders(
        roots: [String],
        fileManager: FileManager = .default
    ) throws -> [String] {
        var names: [String] = []
        for root in roots where fileManager.fileExists(atPath: root) {
            for entry in try fileManager.contentsOfDirectory(atPath: root) {
                var isDirectory: ObjCBool = false
                if fileManager.fileExists(atPath: root + "/" + entry, isDirectory: &isDirectory), isDirectory.boolValue {
                    names.append(entry)
                }
            }
        }
        return unaccountedFactorySettingsFolders(names)
    }

    // MARK: - Seed catalog

    private struct Seed {
        let id: String
        let name: String
        let type: StockPluginType
        let category: String
        let menu: [String]
        let write: StockPluginSafeWriteCapability
        let parameters: [StockPluginParameterMetadata]
        let notes: [String]
    }

    private static func fx(
        _ idSuffix: String,
        _ name: String,
        _ category: String,
        type: StockPluginType = .effect,
        write: StockPluginSafeWriteCapability = .none,
        parameters: [StockPluginParameterMetadata] = [],
        notes: [String] = []
    ) -> Seed {
        Seed(
            id: "logic.stock.effect.\(idSuffix)",
            name: name,
            type: type,
            category: category,
            menu: ["Audio FX", category, name],
            write: write,
            parameters: parameters,
            notes: notes
        )
    }

    private static func inst(_ idSuffix: String, _ name: String, _ category: String, notes: [String] = []) -> Seed {
        Seed(
            id: "logic.stock.instrument.\(idSuffix)",
            name: name,
            type: .instrument,
            category: category,
            menu: ["Instrument", name],
            write: .none,
            parameters: [],
            notes: notes
        )
    }

    private static func midiFX(_ idSuffix: String, _ name: String, notes: [String] = []) -> Seed {
        Seed(
            id: "logic.stock.midi_fx.\(idSuffix)",
            name: name,
            type: .midiEffect,
            category: "MIDI FX",
            menu: ["MIDI FX", name],
            write: .none,
            parameters: [],
            notes: notes
        )
    }

    /// Controls-view continuous rows written through `ax_controls_view_slider_axvalue`:
    /// AXValue is set on the bare slider and the display slider is re-read. The raw
    /// value is an integer step inside the slider's own [AXMinValue, AXMaxValue]; the
    /// engineering display (%, ms, s, Hz, dB...) is reported verbatim, never converted,
    /// so `valueRange` stays nil and the bounds are read from the live slider.
    /// Only `measured` rows (written live) become writable; any other slider row keeps its
    /// read-only metadata until it is measured (fail closed).
    private static func controlsViewSliderWritable(
        _ rows: [StockPluginParameterMetadata], measured: Set<String>, plugin: String
    ) -> [StockPluginParameterMetadata] {
        rows.map { row in
            guard row.controlsViewControlRole == "AXSlider",
                  row.readbackMethod == "ax_controls_view_slider_display",
                  measured.contains(row.id) else { return row }
            return StockPluginParameterMetadata(
                id: row.id, displayName: row.displayName, unit: row.unit, acceptedUnits: row.acceptedUnits, valueRange: nil,
                writeMethod: "ax_controls_view_slider_axvalue", readbackMethod: row.readbackMethod,
                readbackUnit: row.readbackUnit, tolerance: 0,
                controlsViewRowLabel: row.controlsViewRowLabel, controlsViewControlRole: row.controlsViewControlRole,
                availabilityState: .inferred,
                provenance: StockPluginProvenance(
                    source: "live_logic",
                    method: "controls_view_bare_slider_axvalue_write",
                    observedAt: "2026-12-28",
                    logicVersion: "13.0 (7801)",
                    locale: "fr-FR",
                    sourcePath: nil,
                    inferenceReason: "measured live 2026-12-28 fr-FR Logic 13.0 7801: \(plugin) \(row.id) written through set_param_verified on the bare slider, State A with the display slider read back",
                    evidence: row.provenance.evidence.filter { !$0.hasPrefix("read-only metadata") } + [
                        "docs/observations/2026-12-28-controls-view-two-sliders.json: AXValue on the bare slider lands exactly, on the display slider it moves one step"]
                )
            )
        }
    }

    private static let noiseGateParameters = [
        ("threshold", "Threshold", "dB", "Threshold:"),
        ("hysteresis", "Hysteresis", "dB", "Hysteresis:"),
        ("reduction", "Reduction", "dB", "Reduction:"),
        ("attack", "Attack", "ms", "Attack:"),
        ("hold", "Hold", "ms", "Hold:"),
        ("release", "Release", "ms", "Release:"),
        ("high_cutoff", "High Cutoff", "Hz", "High Cutoff:"),
        ("low_cutoff", "Low Cutoff", "Hz", "Low Cutoff:"),
        ("lookahead", "Lookahead", "ms", "Lookahead:"),
    ].map { id, name, unit, row in
        StockPluginParameterMetadata(id: id, displayName: name, unit: unit,
            valueRange: nil, writeMethod: nil, readbackMethod: "ax_controls_view_slider_display",
            readbackUnit: "raw_ax_value", controlsViewRowLabel: row, controlsViewControlRole: "AXSlider",
            availabilityState: .observed,
            provenance: noiseGateReadObservation(["\(row) one display-bearing slider, one raw-only slider and its value indicator",
                "AXValue is an opaque host value; the engineering display is preserved verbatim"]))
    } + [
        StockPluginParameterMetadata(id: "sidechain_filter_mode", displayName: "Sidechain Filter Mode", unit: "string",
            valueRange: nil, writeMethod: nil, readbackMethod: "ax_controls_view_popup_value",
            readbackChoices: ["Bandpass", "Band Reject"],
            controlsViewRowLabel: "Characteristics:", controlsViewControlRole: "AXPopUpButton",
            availabilityState: .observed,
            provenance: noiseGateReadObservation(["Characteristics: AXPopUpButton selected AXValue=Band Reject",
                "observed choices: Bandpass, Band Reject; read-only access never opens the popup",
                "configured filter selection and cutoff values do not establish whether the filter is enabled"]))
    ]

    private static func noiseGateReadObservation(_ evidence: [String]) -> StockPluginProvenance {
        .observed(method: "controls_view_read_only_observation",
            observedAt: "2026-10-24T22:23:23.601Z", logicVersion: nil, locale: "ko-KR",
            evidence: evidence + ["read-only metadata; no parameter write qualification"])
    }

    private static let sampleDelayParameters = [
        ("left_delay", "Left Delay", "Left Delay:"),
        ("right_delay", "Right Delay", "Right Delay:"),
    ].map { id, name, row in
        StockPluginParameterMetadata(id: id, displayName: name, unit: "samples",
            valueRange: nil, writeMethod: nil, readbackMethod: "ax_controls_view_sample_count",
            controlsViewRowLabel: row, controlsViewControlRole: "AXSlider",
            availabilityState: .observed,
            provenance: .observed(method: "controls_view_read_only_observation",
                observedAt: "2026-10-24T22:05:20.252Z", logicVersion: nil, locale: "ko-KR",
                evidence: ["Left Delay: raw=1, display=1 samples; Right Delay: raw=0, display=0 samples",
                    "Unit: Samples/ms named one-hot radio pair",
                    "ms mode changes AXValue representation; sample reads require Samples mode without actuating the selector",
                    "read-only metadata; no parameter write qualification"]))
    } + [
        StockPluginParameterMetadata(id: "delay", displayName: "Delay", unit: "samples",
            valueRange: nil, writeMethod: nil, readbackMethod: "ax_controls_view_sample_count",
            controlsViewRowLabel: "Delay:", controlsViewControlRole: "AXSlider",
            availabilityState: .observed,
            provenance: .observed(method: "controls_view_read_only_observation",
                observedAt: "2026-10-25T20:39:03.412Z", logicVersion: "12.3", locale: "ko-KR",
                evidence: ["explicit mono Sample Delay instance: Delay: raw=35, display=35 samples",
                    "one display-bearing slider, one raw-only slider and its value indicator",
                    "Unit: Samples=1, ms=0; sample reads require stable Samples selection without switching units",
                    "instance format is established by the observed row, not the track channel mode",
                    "read-only metadata; no parameter write qualification"]))
    ]

    /// #1430: Controls rows observed under the Korean UI retain their English labels.
    /// Sliders expose both the raw AXValue and the verbatim display.
    private static func controlsViewReads(_ rows: [(String, String, String, String)],
                                          observedAt: String = "2026-12-12",
                                          evidence: String) -> [StockPluginParameterMetadata] {
        rows.map { id, name, row, role in
            StockPluginParameterMetadata(id: id, displayName: name,
                unit: role == "AXPopUpButton" ? "string" : "raw_ax_value",
                valueRange: nil, writeMethod: nil,
                readbackMethod: role == "AXPopUpButton"
                    ? "ax_controls_view_popup_current_value" : "ax_controls_view_slider_display",
                controlsViewRowLabel: row, controlsViewControlRole: role,
                availabilityState: .observed,
                provenance: .observed(method: "controls_view_read_only_observation",
                    observedAt: observedAt,
                    logicVersion: "\(AXLocalePolicy.currentLogicVersion) (\(AXLocalePolicy.currentLogicBuild))", locale: "ko-KR",
                    evidence: [evidence, "read-only metadata; no parameter write qualification"]))
        }
    }

    // logic-canon://madsp/Space%20Designer/-/57#name
    //   value: Load IR
    // logic-canon://madsp/Space%20Designer/-/3#name
    //   value: Predelay
    // logic-canon://madsp/Space%20Designer/-/4#name
    //   value: Length
    // logic-canon://madsp/Space%20Designer/-/1#name
    //   value: Dry Output
    // logic-canon://madsp/Space%20Designer/-/2#name
    //   value: Wet Output
    private static let spaceDesignerParameters = controlsViewReads([
        ("load_ir", "Load IR", "Load IR:", "AXPopUpButton"),
        ("predelay", "Predelay", "Predelay:", "AXSlider"),
        ("length", AXLocalePolicy.eventListColumnLength.canonical, "Length:", "AXSlider"),
        ("dry_output", "Dry Output", "Output Dry:", "AXSlider"),
        ("wet_output", "Wet Output", "Output Wet:", "AXSlider"),
    ], observedAt: "2026-12-14", evidence: "Space Designer Controls view on a mono-to-stereo insert under the Korean UI.")

    // logic-canon://madsp/Stereo%20Delay/-/3#name
    //   value: Delay Time Left
    // logic-canon://madsp/Stereo%20Delay/-/4#name
    //   value: Delay Time Right
    // logic-canon://madsp/Stereo%20Delay/-/12#name
    //   value: Note Left
    // logic-canon://madsp/Stereo%20Delay/-/14#name
    //   value: Note Right
    // logic-canon://madsp/Stereo%20Delay/-/5#name
    //   value: Feedback Left
    // logic-canon://madsp/Stereo%20Delay/-/6#name
    //   value: Feedback Right
    // logic-canon://madsp/Stereo%20Delay/-/7#name
    //   value: Crossfeed L->R
    // logic-canon://madsp/Stereo%20Delay/-/8#name
    //   value: Crossfeed R->L
    // logic-canon://madsp/Stereo%20Delay/-/24#name
    //   value: Low Cut Left
    // logic-canon://madsp/Stereo%20Delay/-/26#name
    //   value: Low Cut Right
    // logic-canon://madsp/Stereo%20Delay/-/23#name
    //   value: High Cut Left
    // logic-canon://madsp/Stereo%20Delay/-/25#name
    //   value: High Cut Right
    // logic-canon://madsp/Stereo%20Delay/-/1#name
    //   value: Mix Left
    // logic-canon://madsp/Stereo%20Delay/-/2#name
    //   value: Mix Right
    // logic-canon://madsp/Stereo%20Delay/-/11#name
    //   value: Beat Sync
    private static let stereoDelayParameters = controlsViewReads([
        ("note_left", "Note Left", "Left Note:", "AXPopUpButton"),
        ("note_right", "Note Right", "Right Note:", "AXPopUpButton"),
        ("feedback_left", "Feedback Left", "Left Feedback:", "AXSlider"),
        ("feedback_right", "Feedback Right", "Right Feedback:", "AXSlider"),
        ("crossfeed_left_to_right", "Crossfeed L->R", "Crossfeed L->R:", "AXSlider"),
        ("crossfeed_right_to_left", "Crossfeed R->L", "Crossfeed R->L:", "AXSlider"),
        ("low_cut_left", "Low Cut Left", "Left Low Cut:", "AXSlider"),
        ("low_cut_right", "Low Cut Right", "Right Low Cut:", "AXSlider"),
        ("high_cut_left", "High Cut Left", "Left High Cut:", "AXSlider"),
        ("high_cut_right", "High Cut Right", "Right High Cut:", "AXSlider"),
        ("mix_left", "Mix Left", "Left Mix:", "AXSlider"),
        ("mix_right", "Mix Right", "Right Mix:", "AXSlider"),
    ], observedAt: "2026-12-14", evidence: "Stereo Delay Controls view on a mono-to-stereo insert under the Korean UI.") + [
        StockPluginParameterMetadata(
            id: "delay_time_left", displayName: "Delay Time Left", unit: "raw_ax_value",
            valueRange: nil, writeMethod: nil, readbackMethod: "ax_controls_view_single_slider_display",
            controlsViewRowLabel: "Left Delay Time:", controlsViewControlRole: "AXSlider",
            availabilityState: .observed,
            provenance: .observed(method: "controls_view_read_only_observation",
                observedAt: "2026-12-14", logicVersion: "\(AXLocalePolicy.currentLogicVersion) (\(AXLocalePolicy.currentLogicBuild))",
                locale: "ko-KR", evidence: ["Stereo Delay Controls view, Left Delay Time: one AXSlider"])),
        StockPluginParameterMetadata(
            id: "delay_time_right", displayName: "Delay Time Right", unit: "raw_ax_value",
            valueRange: nil, writeMethod: nil, readbackMethod: "ax_controls_view_single_slider_display",
            controlsViewRowLabel: "Right Delay Time:", controlsViewControlRole: "AXSlider",
            availabilityState: .observed,
            provenance: .observed(method: "controls_view_read_only_observation",
                observedAt: "2026-12-14", logicVersion: "\(AXLocalePolicy.currentLogicVersion) (\(AXLocalePolicy.currentLogicBuild))",
                locale: "ko-KR", evidence: ["Stereo Delay Controls view, Right Delay Time: one AXSlider"])),
        StockPluginParameterMetadata(
            id: "beat_sync", displayName: "Beat Sync", unit: "boolean",
            valueRange: nil, writeMethod: nil, readbackMethod: "ax_controls_view_checkbox_value",
            controlsViewRowLabel: "Beat Sync:", controlsViewControlRole: "AXCheckBox",
            availabilityState: .observed,
            provenance: .observed(method: "controls_view_read_only_observation",
                observedAt: "2026-12-14", logicVersion: "\(AXLocalePolicy.currentLogicVersion) (\(AXLocalePolicy.currentLogicBuild))",
                locale: "ko-KR", evidence: ["Stereo Delay Controls view, Beat Sync: one AXCheckBox"])),
    ]

    // Tape Delay row names, cited from Logic's plug-in data:
    // logic-canon://madsp/Tape%20Delay/-/8#name
    //   value: Note
    // logic-canon://madsp/Tape%20Delay/-/4#name
    //   value: Feedback
    // logic-canon://madsp/Tape%20Delay/-/6#name
    //   value: Low Cut
    // logic-canon://madsp/Tape%20Delay/-/5#name
    //   value: High Cut
    // logic-canon://madsp/Tape%20Delay/-/11#name
    //   value: Flutter Rate
    // logic-canon://madsp/Tape%20Delay/-/12#name
    //   value: Flutter Intensity
    // logic-canon://madsp/Tape%20Delay/-/20#name
    //   value: Dry
    // logic-canon://madsp/Tape%20Delay/-/21#name
    //   value: Wet
    // Delay Time uses the single-slider reader, as the Stereo Delay delay times do:
    // logic-canon://madsp/Tape%20Delay/-/23#name
    //   value: Delay Time
    private static let tapeDelayParameters = controlsViewSliderWritable(
        tapeDelayReads, measured: ["dry", "wet", "feedback", "low_cut", "high_cut", "flutter_rate", "flutter_intensity"],
        plugin: "tape_delay")

    private static let tapeDelayReads = controlsViewReads([
        ("note", AXLocalePolicy.pluginNoteTitle, "Note:", "AXPopUpButton"),
        ("feedback", "Feedback", "Feedback:", "AXSlider"),
        ("low_cut", "Low Cut", "Low Cut:", "AXSlider"),
        ("high_cut", "High Cut", "High Cut:", "AXSlider"),
        ("flutter_rate", "Flutter Rate", "Flutter Rate:", "AXSlider"),
        ("flutter_intensity", "Flutter Intensity", "Flutter Intensity:", "AXSlider"),
        ("dry", "Dry", "Dry:", "AXSlider"),
        ("wet", "Wet", "Wet:", "AXSlider"),
    ], evidence: "Tape Delay Controls view: Note popup 1/4; slider rows carry a display slider, a raw slider and an indicator") + [
        StockPluginParameterMetadata(
            id: "delay_time", displayName: "Delay Time", unit: "raw_ax_value",
            valueRange: nil, writeMethod: nil, readbackMethod: "ax_controls_view_single_slider_display",
            controlsViewRowLabel: "Delay Time:", controlsViewControlRole: "AXSlider",
            availabilityState: .observed,
            provenance: .observed(method: "controls_view_read_only_observation",
                observedAt: "2026-12-15", logicVersion: "\(AXLocalePolicy.currentLogicVersion) (\(AXLocalePolicy.currentLogicBuild))",
                locale: "ko-KR", evidence: ["Tape Delay Controls view, Delay Time: one AXSlider"])),
        // Tempo Sync is a one-hot radio pair, Free/Sync, read from its current selection only.
        StockPluginParameterMetadata(
            id: "tempo_sync", displayName: "Tempo Sync", unit: "boolean",
            valueRange: nil, writeMethod: nil, readbackMethod: "ax_controls_view_radio_pair",
            readbackOffTitle: "Free", readbackOnTitle: "Sync",
            controlsViewRowLabel: "Tempo Sync:", controlsViewControlRole: "AXRadioButton",
            availabilityState: .observed,
            provenance: .observed(method: "controls_view_radio_pair_read_only_observation",
                observedAt: "2026-12-15", logicVersion: "\(AXLocalePolicy.currentLogicVersion) (\(AXLocalePolicy.currentLogicBuild))",
                locale: "ko-KR", evidence: ["Tape Delay Controls view, Tempo Sync: radio pair Free, Sync; AXValue 0/1"])),
    ]

    // Overdrive row names:
    // logic-canon://madsp/Overdrive/-/1#name
    //   value: Drive
    // logic-canon://madsp/Overdrive/-/2#name
    //   value: Tone
    // logic-canon://madsp/Overdrive/-/3#name
    //   value: Output
    private static let overdriveParameters = controlsViewReads([
        ("drive", "Drive", "Drive:", "AXSlider"),
        ("tone", "Tone", "Tone:", "AXSlider"),
        ("output", AXLocalePolicy.mixerTypeFilterOutput.canonical, "Output:", "AXSlider"),
    ], evidence: "Overdrive Controls view: Drive, Tone, Output slider rows")

    // logic-canon://madsp/ChromaVerb/-/3#name
    //   value: Room Type
    // logic-canon://madsp/ChromaVerb/-/4#name
    //   value: Predelay
    // logic-canon://madsp/ChromaVerb/-/6#name
    //   value: Decay Time
    // logic-canon://madsp/ChromaVerb/-/9#name
    //   value: Size
    // logic-canon://madsp/ChromaVerb/-/10#name
    //   value: Density
    // logic-canon://madsp/ChromaVerb/-/11#name
    //   value: Distance
    // logic-canon://madsp/ChromaVerb/-/1#name
    //   value: Dry
    // logic-canon://madsp/ChromaVerb/-/2#name
    //   value: Wet
    private static let chromaVerbParameters = controlsViewSliderWritable(
        chromaVerbReads, measured: ["dry", "wet", "predelay", "decay_time", "size", "density", "distance"],
        plugin: "chromaverb")

    private static let chromaVerbReads = controlsViewReads([
        ("room_type", "Room Type", "Room Type:", "AXPopUpButton"),
        ("predelay", "Predelay", "Predelay:", "AXSlider"),
        ("decay_time", "Decay Time", "Decay Time:", "AXSlider"),
        ("size", "Size", "Size:", "AXSlider"),
        ("density", "Density", "Density:", "AXSlider"),
        ("distance", "Distance", "Distance:", "AXSlider"),
        ("dry", "Dry", "Dry:", "AXSlider"),
        ("wet", "Wet", "Wet:", "AXSlider"),
    ], observedAt: "2026-12-13", evidence: "ChromaVerb Controls view, mono to stereo. Room Type popup reads Room. Predelay reads 8 ms and Decay Time reads 1.10 s.")

    private static let gainParameters = [
        StockPluginParameterMetadata(
            id: "gain",
            displayName: "Gain",
            unit: "dB",
            valueRange: StockPluginValueRange(min: -96, max: 24, defaultValue: 0),
            writeMethod: nil,
            readbackMethod: "ax_controls_view_slider_display",
            readbackUnit: "raw_ax_value",
            controlsViewRowLabel: "Gain:",
            controlsViewControlRole: "AXSlider",
            availabilityState: .observed,
            provenance: gainReadObservation([
                "Gain: AXSlider raw=959; AXValueDescription=-0.1 dB",
                "one display-bearing slider, one raw-only slider and its value indicator",
            ])
        ),
    ] + [
        ("phase_invert_left", "Phase Invert Left", "Phase Left:", "Norm", "Inv"),
        ("phase_invert_right", "Phase Invert Right", "Phase Right:", "Norm", "Inv"),
        ("swap_lr", "Swap L/R", "Swap L/R:", "Norm", "Swap"),
        ("mono", AXLocalePolicy.pluginFormatMono.canonical, "Make Mono:", AXLocalePolicy.pluginFormatStereo.canonical, AXLocalePolicy.pluginFormatMono.canonical),
    ].map { id, name, row, off, on in
        StockPluginParameterMetadata(id: id, displayName: name, unit: "boolean",
            valueRange: nil, writeMethod: nil, readbackMethod: "ax_controls_view_radio_pair",
            readbackOffTitle: off, readbackOnTitle: on,
            controlsViewRowLabel: row, controlsViewControlRole: "AXRadioButton",
            availabilityState: .observed,
            provenance: gainReadObservation(["\(row) radio pair: \(off), \(on); AXValue 0/1"]))
    } + [
        StockPluginParameterMetadata(id: "phase_invert", displayName: "Phase Invert", unit: "boolean",
            valueRange: nil, writeMethod: nil, readbackMethod: "ax_controls_view_radio_pair",
            readbackOffTitle: "Norm", readbackOnTitle: "Inv",
            controlsViewRowLabel: "Phase Invert:", controlsViewControlRole: "AXRadioButton",
            availabilityState: .observed,
            provenance: .observed(method: "controls_view_read_only_observation",
                observedAt: "2026-10-25T20:25:55.279Z", logicVersion: "12.3", locale: "ko-KR",
                evidence: ["explicit mono Gain instance: Phase Invert: Norm=0, Inv=1",
                    "Controls view exposes the named one-hot radio pair; the native editor checkbox is not used",
                    "instance format is established by the observed row, not the track channel mode",
                    "read-only metadata; no parameter write qualification"]))
    ]

    private static func gainReadObservation(_ evidence: [String]) -> StockPluginProvenance {
        .observed(method: "controls_view_read_only_observation",
            observedAt: "2026-10-24T21:21:52.596Z", logicVersion: nil, locale: "ko-KR",
            evidence: evidence + ["read-only metadata; no parameter write qualification"])
    }

    /// The raw-value pair each parameter was actually driven between on 2026-09-14, and the
    /// walk that the sweep observed. These are readings, not a policy: a change here is a claim
    /// that a different sweep happened.
    ///
    /// Chosen inside each declared raw range, close enough together that the increment walk
    /// finishes quickly and far enough apart that arriving is distinguishable from not moving.
    /// `set_eq_band_verified` reads the control back after the write and refuses on a mismatch, so
    /// every one of these pairs is a write whose landing was observed rather than assumed.
    private static func measuredReciprocalPair(
        for parameter: ChannelEQBandCatalog.Parameter
    ) -> (from: Int, to: Int)? {
        switch parameter.parameterName {
        case "Frequency": return (500, 560)
        case "Gain": return (200, 240)
        case "Q": return parameter.range.upperBound == 52 ? (20, 26) : (50, 63)
        default: return nil
        }
    }

    /// Measured live on 2026-08-30: the ranges are raw `AXValue` bounds and an
    /// apparent AXValue assignment advances this slider by a single increment
    /// toward its target.
    private static let channelEQParameters: [StockPluginParameterMetadata] =
        ChannelEQBandCatalog.parameters.map { parameter in
            StockPluginParameterMetadata(
                id: parameter.id,
                displayName: parameter.displayName,
                unit: parameter.rawUnit,
                acceptedUnits: parameter.declaredUnits,
                valueRange: StockPluginValueRange(
                    min: parameter.range.lowerBound,
                    max: parameter.range.upperBound,
                    defaultValue: nil
                ),
                writeMethod: "ax_slider_increment_walk",
                readbackMethod: "ax_slider_axvalue",
                tolerance: 0,
                axDescription: parameter.axDescription,
                // Split by what was MEASURED, not by band shape. Every one of the twenty-four
                // was driven through `set_eq_band_verified` on one live Channel EQ. Six refused
                // with `increment_walk_no_progress` and they are exactly the two CUT bands on all
                // three of their parameters; eighteen reached State A.
                //
                // Those eighteen are `.verified` because they now carry what this catalog means by
                // the word, and not before. On 2026-09-13 the same eighteen had a ONE-WAY State A
                // and were deliberately left `.observed`: `hasVerifiedParameterWriteObservation`
                // requires a measured transition AND its reverse, and a round trip that succeeded
                // once in one direction is not bidirectional actuation. On 2026-09-14 the sweep was
                // run again as A -> B -> A, with a fourth write of the same value for idempotency:
                // **18 of 18 reciprocal, 18 of 18 idempotent**, each step State A with the readback
                // matching. The idempotent write is its own small reading — it walks zero steps and
                // still verifies, so "already there" is distinguishable from "moved there".
                //
                // WHY the Cut bands refuse is still not established. The obvious guess is that they
                // ship disabled; it was not measured, so they stay `.observed` rather than being
                // called unavailable on a hunch.
                availabilityState: parameter.bandName.hasSuffix("Cut") ? .observed : .verified,
                provenance: parameter.bandName.hasSuffix("Cut")
                    ? .observed(
                        method: "ax_slider_range_and_increment_measurement",
                        observedAt: "2026-08-30T00:00:00Z",
                        logicVersion: nil,
                        locale: nil,
                        evidence: [
                            "raw_axvalue_range_measured_live_2026-08-30",
                            "axvalue_increment_walk_measured_live_2026-08-30",
                            "no_write_round_trip_claimed",
                            "write_round_trip_refused_live_2026-09-13_increment_walk_no_progress",
                        ]
                    )
                    : .verified(
                        source: "live_logic",
                        method: "set_eq_band_verified_reciprocal_write_readback",
                        observedAt: "2026-09-14T00:00:00Z",
                        logicVersion: "12.3",
                        locale: "ko-KR",
                        evidence: channelEQVerifiedEvidence(for: parameter)
                    )
            )
        }

    /// The structured evidence records for one verified Channel EQ parameter.
    ///
    /// Structured rather than reassuring prose, because `hasVerifiedParameterWriteObservation`
    /// actually parses this: it checks the named public operation against the set the registry
    /// declares, binds the observation to this parameter's own `writeMethod`, and requires a
    /// transition together with its reverse. Free text would satisfy none of that.
    private static func channelEQVerifiedEvidence(
        for parameter: ChannelEQBandCatalog.Parameter
    ) -> [String] {
        guard let pair = measuredReciprocalPair(for: parameter) else {
            // Unreachable for the six band parameters this branch serves, and it must stay a
            // refusal rather than a default: an empty evidence list fails validation loudly, while
            // a plausible-looking fabricated transition would pass.
            return []
        }
        return [
            "raw_axvalue_range_measured_live_2026-08-30",
            "axvalue_increment_walk_measured_live_2026-08-30",
            "operation=logic_plugins.set_eq_band_verified",
            "write_method=ax_slider_increment_walk",
            "observed_transition=\(pair.from)->\(pair.to)",
            "observed_transition=\(pair.to)->\(pair.from)",
            "idempotent_rewrite_verified_live_2026-09-14",
            "readback_matched_request_live_2026-09-14",
        ]
    }

    /// Compressor `threshold` — the first verified-writable stock parameter.
    /// Current public release evidence records the AX write/readback boundary:
    /// the control is an
    /// `AXSlider` with `AXDescription="Threshold"`, `AXValue` in a normalized
    /// 0...100 range, `AXValueDescription` "X %". `set AXValue 60` → reads back
    /// 60 ("60 %"); the value is normalized %, NOT dB (Logic AX does not expose
    /// the dB mapping). `AXIdentifier` ("_NS:153") is an unstable NSView id, so
    /// identification is by `AXDescription` only.
    private static let compressorParameters = controlsViewSliderWritable([
        StockPluginParameterMetadata(
            id: "threshold",
            displayName: "Threshold",
            unit: "normalized",
            acceptedUnits: ["normalized", "percent", "%"],
            valueRange: StockPluginValueRange(min: 0, max: 100, defaultValue: nil),
            writeMethod: "ax_slider_axvalue",
            readbackMethod: "ax_slider_axvalue",
            tolerance: 1.0,
            axDescription: "Threshold",
            availabilityState: .inferred,
            provenance: StockPluginProvenance(
                source: "static_catalog",
                method: "logic_stock_plugin_schema",
                observedAt: nil,
                logicVersion: nil,
                locale: nil,
                sourcePath: nil,
                inferenceReason: "AX slider write/readback round-trip proven on a duplicate and carried in current public release evidence; not census-verified on this machine in this response",
                evidence: ["parameter_write_readback", "CHANGELOG.md"]
            )
        ),
        // ADR-011 / ADR-018, measured on this machine 2026-09-02. In the
        // Compressor's Controls view the name is the AXRow's AXStaticText,
        // while the AXCheckBox itself exposes only AXValue. AXPress 0→1 and
        // 1→0 both completed with observed readback. The editor anchor remains
        // Threshold only for acquiring the already-known Compressor window;
        // it is never used to address either checkbox.
        StockPluginParameterMetadata(
            id: "limiter_on",
            displayName: "Limiter On",
            unit: "boolean",
            valueRange: StockPluginValueRange(min: 0, max: 1, defaultValue: nil),
            writeMethod: "ax_controls_view_checkbox_press",
            readbackMethod: "ax_controls_view_checkbox_value",
            tolerance: 0,
            controlsViewRowLabel: "Limiter On",
            controlsViewControlRole: "AXCheckBox",
            editorWindowAnchorAXDescription: "Threshold",
            availabilityState: .verified,
            provenance: StockPluginProvenance(
                source: "release_binary_live_drive",
                method: "logic_plugins.set_param_verified.ax_controls_view_checkbox_press",
                observedAt: "2026-09-02T11:30:17+09:00",
                logicVersion: nil,
                locale: "ko-KR",
                sourcePath: nil,
                inferenceReason: nil,
                evidence: [
                    "operation=logic_plugins.set_param_verified",
                    "write_method=ax_controls_view_checkbox_press",
                    "observed_transition=0->1",
                    "observed_transition=1->0",
                    "artifact=release_binary_head_67ba2e8d_2026-09-02",
                ]
            )
        ),
        StockPluginParameterMetadata(
            id: "auto_release",
            displayName: "Auto Release",
            unit: "boolean",
            valueRange: StockPluginValueRange(min: 0, max: 1, defaultValue: nil),
            writeMethod: "ax_controls_view_checkbox_press",
            readbackMethod: "ax_controls_view_checkbox_value",
            tolerance: 0,
            controlsViewRowLabel: "Auto Release",
            controlsViewControlRole: "AXCheckBox",
            editorWindowAnchorAXDescription: "Threshold",
            availabilityState: .verified,
            provenance: StockPluginProvenance(
                source: "release_binary_live_drive",
                method: "logic_plugins.set_param_verified.ax_controls_view_checkbox_press",
                observedAt: "2026-09-02T11:30:17+09:00",
                logicVersion: nil,
                locale: "ko-KR",
                sourcePath: nil,
                inferenceReason: nil,
                evidence: [
                    "operation=logic_plugins.set_param_verified",
                    "write_method=ax_controls_view_checkbox_press",
                    "observed_transition=0->1",
                    "observed_transition=1->0",
                    "artifact=release_binary_head_67ba2e8d_2026-09-02",
                ]
            )
        ),
        // This is not a write capability. It preserves the negative live
        // measurement so a caller requesting Gain gets the reason that was
        // established instead of an optimistic generic AX-settable path.
        StockPluginParameterMetadata(
            id: "gain",
            displayName: "Gain",
            unit: "raw_ax_value",
            valueRange: nil,
            writeMethod: nil,
            readbackMethod: "ax_value_observed",
            controlsViewRowLabel: "Gain",
            controlsViewControlRole: "AXSlider",
            controlsViewActuationState: .measuredNotActuable,
            availabilityState: .observed,
            provenance: .observed(
                method: "controls_view_axslider_nonactuation_measurement",
                observedAt: "2026-09-02T11:30:17+09:00",
                logicVersion: nil,
                locale: "ko-KR",
                evidence: [
                    // Evidence from the observed Controls-view probe. The catalog
                    // validator requires corroborating write/readback evidence;
                    // this token alone is not sufficient to verify a parameter.
                    "parameter_readback",
                    "controls-view-write-20260902-113017",
                    "AXValue set and AXIncrement x5 reported success while Gain remained 48.0000",
                ]
            )
        ),
        // Apple's parameter metadata pins the shipped name:
        // logic-canon://madsp/Compressor/-/2#name = "Ratio".
        // Its Controls row has the two sliders of every continuous row. On 2026-12-28 AXValue on the bare
        // one landed exactly at raw 0, 20, 34, 35, 52 and 85, and Logic showed the numbers of
        // `OSCParameterTable`'s ratio scale. The 2026-09-02 record of a slider that does not move does not
        // say which of the two was written.
        StockPluginParameterMetadata(
            id: "ratio",
            displayName: "Ratio",
            unit: "raw_ax_value",
            acceptedUnits: ["raw_ax_value", ":1"],
            valueRange: nil,
            writeMethod: nil,
            readbackMethod: "ax_controls_view_slider_display",
            controlsViewRowLabel: "Ratio",
            controlsViewControlRole: "AXSlider",
            availabilityState: .observed,
            provenance: .observed(
                method: "exact_head_get_param_verified_read_only_observation",
                observedAt: "2026-10-29T21:41:32.922880+00:00",
                logicVersion: "12.3 (6674)",
                locale: "ko-KR",
                evidence: [
                    "parameter_readback",
                    "controls-view-write-20260902-113017",
                    "State A observed raw 18 and verbatim display 2.1:1 on the protected fixture",
                    "docs/observations/2026-10-30-299-compressor-ratio-attack-read-only-state-a.json",
                ]
            )
        ),
        // The same measured Controls table associates Knee with a display-bearing
        // slider. Its raw AX value remains opaque: no normalization or actuation
        // was measured, so the reader returns Logic's display verbatim and the
        // catalog grants no write method.
        StockPluginParameterMetadata(
            id: "knee",
            displayName: "Knee",
            unit: "raw_ax_value",
            valueRange: nil,
            writeMethod: nil,
            readbackMethod: "ax_controls_view_slider_display",
            controlsViewRowLabel: "Knee",
            controlsViewControlRole: "AXSlider",
            controlsViewActuationState: .unmeasured,
            availabilityState: .observed,
            provenance: .observed(
                method: "exact_head_get_param_verified_read_only_observation",
                observedAt: "2026-10-29T04:15:10Z",
                logicVersion: "12.3 (6674)",
                locale: "ko-KR",
                evidence: [
                    "parameter_readback",
                    "docs/observations/2026-10-29-299-compressor-knee-read-only-state-a.json",
                    "State A observed raw 7 and verbatim display 0.7 on the protected fixture",
                    "No Knee write or raw-to-normalized conversion was measured",
                ]
            )
        ),
        // Logic's Compressor Controls view exposes Peak/RMS as a named,
        // one-hot radio pair. This entry observes that current selection only:
        // no actuation was attempted or inferred from radio readability.
        StockPluginParameterMetadata(
            id: "rms_mode",
            displayName: "RMS Mode",
            unit: "boolean",
            valueRange: nil,
            writeMethod: nil,
            readbackMethod: "ax_controls_view_radio_pair",
            readbackOffTitle: "Peak",
            readbackOnTitle: "RMS",
            controlsViewRowLabel: "Peak/RMS",
            controlsViewControlRole: "AXRadioButton",
            controlsViewActuationState: .unmeasured,
            availabilityState: .observed,
            provenance: .observed(
                method: "controls_view_radio_pair_read_only_observation",
                observedAt: "2026-10-29T16:07:03.668599Z",
                logicVersion: "12.3 (6674)",
                locale: "ko-KR",
                evidence: [
                    "parameter_readback",
                    "Audio 13 Compressor Controls row Peak/RMS: exposes Peak=0 and RMS=1",
                    "The named pair was observed without pressing either radio button",
                    "The native editor view was restored and the plug-in window was closed",
                    "No Peak/RMS write or actuation behavior was measured",
                ]
            )
        ),
        // The measured Controls table associates this value with the Attack
        // row and exposes both a raw AXValue and Logic's engineering display.
        // No Attack actuation was measured, so the raw value stays opaque and
        // this entry deliberately grants no write method.
        StockPluginParameterMetadata(
            id: "attack",
            displayName: "Attack",
            unit: "raw_ax_value",
            valueRange: nil,
            writeMethod: nil,
            readbackMethod: "ax_controls_view_slider_display",
            controlsViewRowLabel: "Attack",
            controlsViewControlRole: "AXSlider",
            controlsViewActuationState: .unmeasured,
            availabilityState: .observed,
            provenance: .observed(
                method: "exact_head_get_param_verified_read_only_observation",
                observedAt: "2026-10-29T21:41:32.922880+00:00",
                logicVersion: "12.3 (6674)",
                locale: "ko-KR",
                evidence: [
                    "parameter_readback",
                    "State A observed raw 30 and verbatim display 15.0 ms on the protected fixture",
                    "No Attack write or raw-to-milliseconds conversion was measured",
                    "docs/observations/2026-10-30-299-compressor-ratio-attack-read-only-state-a.json",
                ]
            )
        ),
        // The same measured Controls table names Release and Make Up rows
        // whose sliders expose opaque raw values plus Logic-rendered displays.
        // Neither row has an actuation measurement, so both remain read-only
        // and no milliseconds/decibels conversion is inferred.
        StockPluginParameterMetadata(
            id: "release",
            displayName: "Release",
            unit: "raw_ax_value",
            valueRange: nil,
            writeMethod: nil,
            readbackMethod: "ax_controls_view_slider_display",
            controlsViewRowLabel: "Release",
            controlsViewControlRole: "AXSlider",
            controlsViewActuationState: .unmeasured,
            availabilityState: .observed,
            provenance: .observed(
                method: "exact_head_get_param_verified_read_only_observation",
                observedAt: "2026-10-29T21:16:04.928705+00:00",
                logicVersion: "12.3 (6674)",
                locale: "ko-KR",
                evidence: [
                    "parameter_readback",
                    "Release Controls row exposes a raw AX value and verbatim engineering display",
                    "No Release write or raw-to-milliseconds conversion was measured",
                    "docs/observations/2026-10-30-299-compressor-release-makeup-read-only-state-a.json",
                ]
            )
        ),
        StockPluginParameterMetadata(
            id: "makeup",
            displayName: "Make Up",
            unit: "raw_ax_value",
            valueRange: nil,
            writeMethod: nil,
            readbackMethod: "ax_controls_view_slider_display",
            controlsViewRowLabel: "Make Up",
            controlsViewControlRole: "AXSlider",
            controlsViewActuationState: .unmeasured,
            availabilityState: .observed,
            provenance: .observed(
                method: "exact_head_get_param_verified_read_only_observation",
                observedAt: "2026-10-29T21:16:04.928705+00:00",
                logicVersion: "12.3 (6674)",
                locale: "ko-KR",
                evidence: [
                    "parameter_readback",
                    "Make Up Controls row exposes a raw AX value and verbatim engineering display",
                    "No Make Up write or raw-to-decibels conversion was measured",
                    "docs/observations/2026-10-30-299-compressor-release-makeup-read-only-state-a.json",
                ]
            )
        ),
        // The Mix row carries two sliders. The reader requires a single
        // host display and matching values on both sliders and the indicator.
        StockPluginParameterMetadata(
            id: "mix",
            displayName: "Mix",
            unit: "raw_ax_value",
            valueRange: nil,
            writeMethod: nil,
            readbackMethod: "ax_controls_view_slider_display",
            controlsViewRowLabel: "Mix",
            controlsViewControlRole: "AXSlider",
            controlsViewActuationState: .unmeasured,
            availabilityState: .observed,
            provenance: .observed(
                method: "controls_view_ax_row_observation",
                observedAt: "2026-12-12T07:42:34Z",
                logicVersion: nil,
                locale: "ko-KR",
                evidence: [
                    "parameter_readback",
                    "Platinum Digital, mono Compressor, Output Mix section, Mix row with two AXSliders",
                    "No Mix actuation or raw-to-percent conversion established",
                    "Repeated reads of the same Mix row in Korean and English returned the host display unchanged",
                ]
            )
        ),
        // These rows record readability only. The 2026-09-04 popup census
        // measured that the already-selected value is readable, while the
        // opened menus expose only the current choice or indistinguishable
        // titles. No entry grants a write method or ordinal selection.
        StockPluginParameterMetadata(
            id: "circuit_type",
            displayName: "Circuit Type",
            unit: "string",
            valueRange: nil,
            writeMethod: nil,
            readbackMethod: "ax_controls_view_popup_current_value",
            controlsViewRowLabel: "Circuit Type",
            controlsViewControlRole: "AXPopUpButton",
            controlsViewActuationState: .measuredNotAddressableByName,
            availabilityState: .observed,
            provenance: .observed(
                method: "controls_view_axpopup_read_measurement",
                observedAt: "2026-09-04",
                logicVersion: "12.3 (6674)",
                locale: "ko-KR",
                evidence: [
                    "parameter_readback",
                    "docs/observations/2026-09-04-controls-view-popup-selection.json",
                    "Circuit Type current AXValue Platinum Digital observed",
                    "Popup selection was measured not addressable by name",
                ]
            )
        ),
        StockPluginParameterMetadata(
            id: "auto_gain",
            displayName: "Auto Gain",
            unit: "string",
            valueRange: nil,
            writeMethod: nil,
            readbackMethod: "ax_controls_view_popup_current_value",
            controlsViewRowLabel: "Auto Gain",
            controlsViewControlRole: "AXPopUpButton",
            controlsViewActuationState: .measuredNotAddressableByName,
            availabilityState: .observed,
            provenance: .observed(
                method: "controls_view_axpopup_read_measurement",
                observedAt: "2026-09-04",
                logicVersion: "12.3 (6674)",
                locale: "ko-KR",
                evidence: [
                    "parameter_readback",
                    "docs/observations/2026-09-04-controls-view-popup-selection.json",
                    "Auto Gain current AXValue -12 dB observed",
                    "Three enabled popup items exposed the same -12 dB title; no choice was addressable by name",
                ]
            )
        ),
        StockPluginParameterMetadata(
            id: "distortion",
            displayName: "Distortion",
            unit: "string",
            valueRange: nil,
            writeMethod: nil,
            readbackMethod: "ax_controls_view_popup_current_value",
            controlsViewRowLabel: "Distortion",
            controlsViewControlRole: "AXPopUpButton",
            controlsViewActuationState: .measuredNotAddressableByName,
            availabilityState: .observed,
            provenance: .observed(
                method: "controls_view_axpopup_read_measurement",
                observedAt: "2026-09-04",
                logicVersion: "12.3 (6674)",
                locale: "ko-KR",
                evidence: [
                    "parameter_readback",
                    "docs/observations/2026-09-04-controls-view-popup-selection.json",
                    "Distortion current AXValue Off observed",
                    "The opened popup exposed no separately named alternative choice",
                ]
            )
        ),
    ], measured: ["ratio"], plugin: "compressor") + [
        ("limiter_threshold", "Limiter Threshold"),
        ("input_gain", "Input Gain"),
        ("output_gain", "Output Gain"),
    ].map { key, label in
        StockPluginParameterMetadata(
            id: key, displayName: label, unit: "raw_ax_value", valueRange: nil, writeMethod: nil,
            readbackMethod: "ax_controls_view_slider_display", controlsViewRowLabel: label,
            controlsViewControlRole: "AXSlider", controlsViewActuationState: .unmeasured,
            availabilityState: .observed,
            provenance: .observed(
                method: "controls_view_ax_row_observation", observedAt: "2026-12-12T23:00:12Z",
                logicVersion: nil, locale: "ko-KR",
                evidence: [
                    "Mono Platinum Digital Controls row \(label): two AXSliders in Korean and English",
                    "Row identity only. No write, range or raw-to-display conversion measured.",
                ]
            )
        )
    }

    /// Curated stock catalog seeds. Display names double as probe keys for the
    /// factory settings folders, so they must match Logic's folder spelling
    /// (e.g. "Ringshifter", "DeEsser 2", "Vintage B3").
    private static let seeds: [Seed] = [
        // EQ
        fx(
            "channel_eq",
            "Channel EQ",
            "EQ",
            // Removing the isolated `channelEQParameters` evidence block also
            // returns Channel EQ to insert-only capability in this same edit.
            write: channelEQParameters.isEmpty ? .insertOnly : .parameterWriteReadback,
            parameters: channelEQParameters,
            notes: [
                "Channel EQ ranges and increment-walk behavior were measured live on 2026-08-30.",
                "18 of the 24 named band parameters carry a reciprocal write/readback round trip measured live on 2026-09-14: the six bands that are not Low Cut or High Cut.",
                "The 6 parameters of Low Cut and High Cut carry no round trip. Every write to them refused with increment_walk_no_progress, and why is not established."
            ]
        ),
        fx("linear_phase_eq", "Linear Phase EQ", "EQ"),
        fx("match_eq", "Match EQ", "EQ"),
        fx("single_band_eq", "Single Band EQ", "EQ"),
        fx("vintage_console_eq", "Vintage Console EQ", "EQ"),
        fx("vintage_graphic_eq", "Vintage Graphic EQ", "EQ"),
        fx("vintage_tube_eq", "Vintage Tube EQ", "EQ"),
        // Dynamics
        fx("adaptive_limiter", "Adaptive Limiter", "Dynamics"),
        fx("compressor", "Compressor", "Dynamics", write: .parameterWriteReadback, parameters: compressorParameters,
           notes: ["Threshold is verified-writable via its AXSlider (normalized %). Limiter On and Auto Release are verified-writable via measured Controls-view AXCheckBox press/readback; its Controls-view sliders and popups remain refused."]),
        fx("deesser_2", "DeEsser 2", "Dynamics"),
        fx("enveloper", "Enveloper", "Dynamics"),
        fx("expander", "Expander", "Dynamics"),
        fx("limiter", "Limiter", "Dynamics"),
        fx("multipressor", "Multipressor", "Dynamics"),
        fx("noise_gate", "Noise Gate", "Dynamics", parameters: noiseGateParameters),
        // Reverb
        fx("chromaverb", "ChromaVerb", "Reverb", write: .parameterWriteReadback, parameters: chromaVerbParameters),
        fx("quantec_room_simulator", "Quantec Room Simulator", "Reverb", notes: ["introduced in Logic Pro 11.1; absent on older installs"]),
        fx("silververb", "SilverVerb", "Reverb", notes: ["legacy plugin; may sit in a Legacy submenu depending on Logic version"]),
        fx("space_designer", "Space Designer", "Reverb", parameters: spaceDesignerParameters),
        // Delay
        fx("delay_designer", "Delay Designer", "Delay"),
        fx("echo", "Echo", "Delay"),
        fx("sample_delay", "Sample Delay", "Delay", parameters: sampleDelayParameters),
        fx("stereo_delay", "Stereo Delay", "Delay", parameters: stereoDelayParameters),
        fx("tape_delay", "Tape Delay", "Delay", write: .parameterWriteReadback, parameters: tapeDelayParameters),
        // Modulation
        fx("chorus", "Chorus", "Modulation"),
        fx("ensemble", "Ensemble", "Modulation"),
        fx("flanger", "Flanger", "Modulation"),
        fx("microphaser", "Microphaser", "Modulation"),
        fx("modulation_delay", "Modulation Delay", "Modulation"),
        fx("phaser", "Phaser", "Modulation"),
        fx("ringshifter", "Ringshifter", "Modulation"),
        fx("rotor_cabinet", "Rotor Cabinet", "Modulation"),
        fx("scanner_vibrato", "Scanner Vibrato", "Modulation"),
        fx("spreader", "Spreader", "Modulation"),
        fx("tremolo", "Tremolo", "Modulation"),
        // Distortion
        fx("bitcrusher", "Bitcrusher", "Distortion"),
        fx("chromaglow", "ChromaGlow", "Distortion", notes: ["requires Apple silicon; introduced in Logic Pro 11"]),
        fx("clip_distortion", "Clip Distortion", "Distortion"),
        fx("distortion", "Distortion", "Distortion"),
        fx("distortion_ii", "Distortion II", "Distortion"),
        fx("overdrive", "Overdrive", "Distortion", parameters: overdriveParameters),
        fx("phase_distortion", "Phase Distortion", "Distortion"),
        // Filter
        fx("autofilter", "AutoFilter", "Filter"),
        fx("evoc_20_filterbank", "EVOC 20 Filterbank", "Filter"),
        fx("fuzz_wah", "Fuzz-Wah", "Filter"),
        fx("spectral_gate", "Spectral Gate", "Filter"),
        // Imaging
        fx("direction_mixer", "Direction Mixer", "Imaging"),
        fx("stereo_spread", "Stereo Spread", "Imaging"),
        // Pitch
        fx("pitch_correction", "Pitch Correction", "Pitch"),
        fx("pitch_shifter", "Pitch Shifter", "Pitch"),
        fx("vocal_transformer", "Vocal Transformer", "Pitch"),
        // Utility
        fx("gain", "Gain", AXLocalePolicy.pluginMenuUtility.canonical, type: .utility, write: .insertOnly, parameters: gainParameters,
           notes: ["insert path is a hint unless live Logic evidence upgrades this entry"]),
        fx("io", "I/O", AXLocalePolicy.pluginMenuUtility.canonical, type: .utility, notes: ["external hardware insert utility"]),
        fx("test_oscillator", "Test Oscillator", AXLocalePolicy.pluginMenuUtility.canonical, type: .utility),
        // Metering
        fx("correlation_meter", "Correlation Meter", "Metering", type: .metering),
        fx("level_meter", "Level Meter", "Metering", type: .metering),
        fx("loudness_meter", "Loudness Meter", "Metering", type: .metering),
        fx("multimeter", "MultiMeter", "Metering", type: .metering),
        fx("tuner", "Tuner", "Metering", type: .metering),
        // Specialized
        fx("exciter", "Exciter", "Specialized"),
        fx("subbass", "SubBass", "Specialized"),
        // Multi Effects
        fx("beat_breaker", "Beat Breaker", "Multi Effects", notes: ["introduced in Logic Pro 11"]),
        fx("phat_fx", "Phat FX", "Multi Effects"),
        fx("remix_fx", "Remix FX", "Multi Effects"),
        fx("step_fx", "Step FX", "Multi Effects"),
        // Amps and Pedals
        fx("amp_designer", "Amp Designer", "Amps and Pedals"),
        fx("bass_amp_designer", "Bass Amp Designer", "Amps and Pedals"),
        fx("pedalboard", "Pedalboard", "Amps and Pedals"),
        // Instruments
        inst("alchemy", "Alchemy", "Synthesizer"),
        inst("drum_kit_designer", "Drum Kit Designer", "Drums"),
        inst("drum_machine_designer", "Drum Machine Designer", "Drums", notes: ["hosted via Drum Machine Designer track stacks"]),
        inst("drum_synth", "Drum Synth", "Drums"),
        inst("efm1", "EFM1", "Synthesizer"),
        inst("es_e", "ES E", "Synthesizer", notes: ["legacy ensemble synth"]),
        inst("es_m", "ES M", "Synthesizer", notes: ["legacy mono synth"]),
        inst("es_p", "ES P", "Synthesizer", notes: ["legacy poly synth"]),
        inst("es1", "ES1", "Synthesizer"),
        inst("es2", "ES2", "Synthesizer"),
        inst("evoc_20_polysynth", "EVOC 20 PolySynth", "Synthesizer"),
        inst("external_instrument", "External Instrument", AXLocalePolicy.pluginMenuUtility.canonical),
        inst("playback", "Playback", AXLocalePolicy.pluginMenuUtility.canonical, notes: ["availability varies by Logic version"]),
        inst("quick_sampler", "Quick Sampler", "Sampler"),
        inst("retro_synth", "Retro Synth", "Synthesizer"),
        inst("sample_alchemy", "Sample Alchemy", "Sampler"),
        inst("sampler", "Sampler", "Sampler"),
        inst("sculpture", "Sculpture", "Synthesizer"),
        inst("studio_bass", "Studio Bass", "Bass", notes: ["introduced in Logic Pro 11"]),
        inst("studio_horns", "Studio Horns", "Orchestral"),
        // Its factory settings ship only under `Plug-In Settings Internal`.
        inst("studio_piano", "Studio Piano", "Keyboards"),
        inst("studio_strings", "Studio Strings", "Orchestral"),
        inst("ultrabeat", "Ultrabeat", "Drums", notes: ["legacy drum synth"]),
        inst("vintage_b3", "Vintage B3", "Keyboards"),
        inst("vintage_clav", "Vintage Clav", "Keyboards"),
        inst("vintage_electric_piano", "Vintage Electric Piano", "Keyboards"),
        inst("vintage_mellotron", "Vintage Mellotron", "Keyboards"),
        // MIDI FX
        midiFX("arpeggiator", "Arpeggiator"),
        midiFX("chord_trigger", "Chord Trigger"),
        midiFX("modifier", "Modifier"),
        midiFX("modulator", "Modulator"),
        midiFX("note_repeater", "Note Repeater"),
        midiFX("randomizer", "Randomizer"),
        midiFX("scripter", "Scripter", notes: ["the MCP Scripter channel drives this plugin for parameter writes"]),
        midiFX("transposer", "Transposer"),
        midiFX("velocity_processor", "Velocity Processor"),
    ]

    static var seedCount: Int { seeds.count }

    // MARK: - Factory-settings folders no seed owns

    /// Every folder under a factory-settings root is a seed's display name or a key here, and the
    /// value says why it has no seed. This is the one place that question is answered.
    /// `Scripts/check-factory-settings-folders.py` holds the catalog to it for the two bundle roots
    /// in CI, and refuses a value that is not one of the three reason constructors below. All
    /// three roots, the shared one included, are checked by
    /// `StockPluginFactoryPresetTests/hostFactorySettingsFoldersAreAccountedFor()` on a host that
    /// has the shared root; CI has none, so there it is skipped. Measured against every folder of
    /// the three roots on Logic 12.3 (6674); each unit or variant key is read from
    /// `DefaultPluginMapping.plist` in MAContentTagging.framework.
    static let factorySettingsFolderExclusions: [String: String] = [
        "Auto-Funk": stompbox("0007"),
        "Blue Echo": stompbox("0008"),
        "Candy Fuzz": stompbox("0015"),
        "Classic Wah": stompbox("0026"),
        "Double Dragon": stompbox("0016"),
        "Dr. Octave": stompbox("0034"),
        "Flange Factory": stompbox("0031"),
        "Fuzz Machine": stompbox("0003"),
        "Graphic EQ": stompbox("0035"),
        "Grinder": stompbox("0002"),
        "Grit": stompbox("0037"),
        "Happy Face Fuzz": stompbox("0013"),
        "Heavenly Chorus": stompbox("0021"),
        "Hi-Drive": stompbox("0018"),
        "Modern Wah": stompbox("0027"),
        "Monster Fuzz": stompbox("0014"),
        "OctaFuzz": stompbox("0012"),
        "Phase Tripper": stompbox("0030"),
        "Phaze 2": stompbox("0023"),
        "Rawk! Distortion": stompbox("0017"),
        "Retro Chorus": stompbox("0004"),
        "Robo Flanger": stompbox("0005"),
        "Roswell Ringer": stompbox("0024"),
        "Roto Phase": stompbox("0020"),
        "Spin Box": stompbox("0019"),
        "Spring Box": stompbox("0029"),
        "Squash Compressor": stompbox("0009"),
        "The Vibe": stompbox("0006"),
        "Tie Dye Delay": stompbox("0033"),
        "Total Tremolo": stompbox("0025"),
        "Trem-O-Tone": stompbox("0022"),
        "Tru-Tape Delay": stompbox("0028"),
        "Tube Burner": stompbox("0032"),
        "Vintage Drive": stompbox("0001"),
        "Wham": stompbox("0036"),
        "Analog Basic": variant(of: "ES2", key: "EMAG|0214|0067"),
        "Analog Mono": variant(of: "ES2", key: "EMAG|0214|0068"),
        "Analog Pad": variant(of: "ES2", key: "EMAG|0214|0069"),
        "Analog Swirl": variant(of: "ES2", key: "EMAG|0214|0070"),
        "Analog Sync": variant(of: "ES2", key: "EMAG|0214|0071"),
        "Digital Basic": variant(of: "ES2", key: "EMAG|0214|0072"),
        "Digital Mono": variant(of: "ES2", key: "EMAG|0214|0073"),
        "Digital Stepper": variant(of: "ES2", key: "EMAG|0214|0074"),
        "Piano": variant(of: "Sampler", key: "CLEM|1396788529|0007"),
        "Strings": variant(of: "Sampler", key: "CLEM|1396788529|0008"),
        "Voice": variant(of: "Sampler", key: "CLEM|1396788529|0009"),
        "Tuned Percussion": variant(of: "Sampler", key: "CLEM|1396788529|0010"),
        "Horns": variant(of: "Sampler", key: "CLEM|1396788529|0011"),
        "Woodwind": variant(of: "Sampler", key: "CLEM|1396788529|0012"),
        "Guitar": variant(of: "Sampler", key: "CLEM|1396788529|0013"),
        "Bass": variant(of: "Sampler", key: "CLEM|1396788529|0014"),
        "Drum Kits": variant(of: "Sampler", key: "CLEM|1396788529|0015"),
        "Sound Effects": variant(of: "Sampler", key: "CLEM|1396788529|0016"),
        "Electric Piano": variant(of: "Vintage Electric Piano", key: "EMAG|0213|0020"),
        "Tonewheel Organ": variant(of: "Vintage B3", key: "EMAG|0216|0025"),
        "Electric Clav": variant(of: "Vintage Clav", key: "EMAG|0223|0030"),
        "AVerb": unmeasuredUnit("EMAG|0192|0000"),
        "Church Organ": unmeasuredUnit("CLEM|1396788532|0000"),
        "DeEsser": unmeasuredUnit("EMAG|0160|0000"),
        "EnVerb": unmeasuredUnit("EMAG|0166|0000"),
        "Enhance Timing": unmeasuredUnit("EMAG|0247|0000"),
        "EVOC 20 TrackOscillator": unmeasuredUnit("EMAG|0188|0000"),
        "Hybrid Basic": unmeasuredUnit("CLEM|1396788530|0000"),
        "Hybrid Morph": unmeasuredUnit("CLEM|1396788531|0000"),
        "Klopfgeist": unmeasuredUnit("EMAG|0158|0000"),
        "Multichannel Gain": unmeasuredUnit("EMAG|0265|0000"),
        "PlatinumVerb": unmeasuredUnit("EMAG|0151|0000"),
        "Surround Compressor": unmeasuredUnit("EMAG|0266|0000"),
        "Surround Panner": unmeasuredUnit("EMAG|0262|0000"),
        "EXS24": unmeasuredUnit(nil),
        "Loopback": unmeasuredUnit(nil),
        "Mastering Assistant": unmeasuredUnit(nil),
        "Surround Balancer": unmeasuredUnit(nil),
    ]

    private static func stompbox(_ variant: String) -> String {
        "a Pedalboard stompbox: DefaultPluginMapping.plist maps it to EMAG|0273|\(variant), a variant of "
            + "Pedalboard's unit (EMAG|0273|0000), not a plug-in of its own; the pedalboard seed owns the plug-in"
    }

    private static func variant(of parent: String, key: String) -> String {
        "a variant of \(parent): DefaultPluginMapping.plist maps it to \(key) under \(parent)'s unit, and on "
            + "Logic 12.3 (6674) its folder holds no .pst; the \(parent) seed owns the plug-in"
    }

    private static func unmeasuredUnit(_ key: String?) -> String {
        let mapping = key.map { "a unit of its own in DefaultPluginMapping.plist (\($0))" }
            ?? "not in DefaultPluginMapping.plist"
        return "\(mapping), and where it sits in Logic 12.3's plug-in menus has not been measured; a seed "
            + "would state a menu path nobody read"
    }

    // MARK: - Census overlay

    private static func buildEntry(seed: Seed, census: StockPluginCensus) -> StockPluginCatalogEntry {
        let resolution = resolve(seedID: seed.id, census: census)
        let names = resolution.presetNames

        if resolution.state == .unavailable {
            return StockPluginCatalogEntry(
                id: seed.id,
                displayName: seed.name,
                type: seed.type,
                category: seed.category,
                availabilityState: .unavailable,
                provenance: resolution.provenance,
                insertPaths: [],
                slotSupport: StockPluginSlotSupport(audio: false, instrument: false, midiFX: false, aux: false),
                knownPresets: [],
                parameters: [],
                safeWriteCapabilities: .none,
                limitations: seed.notes + ["recorded as absent by the current census"]
            )
        }

        return StockPluginCatalogEntry(
            id: seed.id,
            displayName: seed.name,
            type: seed.type,
            category: seed.category,
            availabilityState: resolution.state,
            provenance: resolution.provenance,
            insertPaths: [
                StockPluginInsertPath(
                    path: seed.menu,
                    availabilityState: resolution.state,
                    provenance: resolution.provenance
                ),
            ],
            slotSupport: slotSupport(for: seed.type),
            knownPresets: Array(names.prefix(maxFactoryPresetNames)),
            knownPresetsTruncated: names.count > maxFactoryPresetNames || !resolution.scanComplete,
            knownPresetsTotal: resolution.scanComplete ? names.count : nil,
            parameters: seed.parameters,
            safeWriteCapabilities: seed.write,
            limitations: seed.notes
        )
    }

    private static func slotSupport(for type: StockPluginType) -> StockPluginSlotSupport {
        switch type {
        case .effect, .utility, .metering:
            return StockPluginSlotSupport(audio: true, instrument: false, midiFX: false, aux: true, stereo: true, mono: true)
        case .instrument:
            return StockPluginSlotSupport(audio: false, instrument: true, midiFX: false, aux: false)
        case .midiEffect:
            return StockPluginSlotSupport(audio: false, instrument: false, midiFX: true, aux: false)
        }
    }

    private struct StateResolution {
        let state: StockPluginTruthState
        let provenance: StockPluginProvenance
        var presets: [StockPluginFactoryPreset] = []
        var scanComplete = true

        var presetNames: [String] { Array(Set(presets.map(\.name))).sorted() }
    }

    /// Truth-state precedence: contradiction beats confirmation, live evidence
    /// beats local metadata, local metadata beats static knowledge. A
    /// `readback_mismatch` therefore wins over `verified` — contradictory live
    /// evidence must never be silently upgraded (the conflict is also surfaced
    /// via `censusConflicts`). Only census-injected sets can produce
    /// `verified`, `observed`, `readback_mismatch`, or `unavailable`; the
    /// production probe alone never claims more than `manifested`.
    private static func resolve(seedID: String, census: StockPluginCensus) -> StateResolution {
        if census.readbackMismatchPluginIDs.contains(seedID) {
            return StateResolution(
                state: .readbackMismatch,
                provenance: .readbackMismatch(
                    observedAt: census.observedAt,
                    logicVersion: census.logicVersion,
                    locale: census.locale,
                    evidence: ["plugin_identity_readback_mismatch"]
                )
            )
        }
        if census.verifiedPluginIDs.contains(seedID) {
            let manifest = census.localManifests[seedID]
            let presets = manifest?.presets ?? []
            var evidence = ["plugin_identity_readback"]
            if !presets.isEmpty { evidence.append("factory_preset_filenames") }
            return StateResolution(
                state: .verified,
                provenance: .verified(
                    source: "live_logic",
                    method: "ax_insert_readback",
                    observedAt: census.observedAt,
                    logicVersion: census.logicVersion,
                    locale: census.locale,
                    evidence: evidence
                ),
                presets: presets,
                scanComplete: manifest?.scanComplete ?? true
            )
        }
        if census.observedPluginIDs.contains(seedID) {
            let manifest = census.localManifests[seedID]
            let presets = manifest?.presets ?? []
            var evidence = ["menu_item_observed"]
            if !presets.isEmpty { evidence.append("factory_preset_filenames") }
            return StateResolution(
                state: .observed,
                provenance: .observed(
                    method: "ax_menu_observation",
                    observedAt: census.observedAt,
                    logicVersion: census.logicVersion,
                    locale: census.locale,
                    evidence: evidence
                ),
                presets: presets,
                scanComplete: manifest?.scanComplete ?? true
            )
        }
        if census.unavailablePluginIDs.contains(seedID) {
            return StateResolution(
                state: .unavailable,
                provenance: .unavailable(
                    method: "live_census_absence",
                    observedAt: census.observedAt,
                    logicVersion: census.logicVersion,
                    locale: census.locale,
                    evidence: ["absence_checked"]
                )
            )
        }
        if let manifest = census.localManifests[seedID] {
            var evidence = ["factory_plugin_settings_folder"]
            if !manifest.presets.isEmpty {
                evidence.append("factory_preset_filenames")
            }
            return StateResolution(
                state: .manifested,
                provenance: .manifested(
                    sourcePath: manifest.sourcePath,
                    method: "factory_plugin_settings_probe",
                    observedAt: census.observedAt,
                    logicVersion: census.logicVersion,
                    locale: census.locale,
                    evidence: evidence
                ),
                presets: manifest.presets,
                scanComplete: manifest.scanComplete
            )
        }
        return StateResolution(
            state: .inferred,
            provenance: .inferred(reason: "documented Logic stock plugin identity; not verified on this machine in this response")
        )
    }
}
