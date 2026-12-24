import Foundation

/// One row of advice, as `apply_parameters_verified` takes it.
struct AdvisedChange: Encodable, Equatable, Sendable {
    enum Setting: Encodable, Equatable, Sendable {
        case number(Double)
        case on(Bool)
        case name(String)

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .number(let value): try container.encode(value)
            case .on(let value): try container.encode(value)
            case .name(let value): try container.encode(value)
            }
        }
    }

    let param: String
    let value: Setting
    let unit: String
    let reason: String
}

/// #955 B4: `recommend_eq`'s cuts as Channel EQ settings. At most four, the strongest, on Peak 1 to 4 from low
/// to high, never deeper than 6 dB; every value is one Logic can show.
struct ChannelEQAdvice: Equatable, Sendable {
    static let deepestCutDb = -6.0
    let changes: [AdvisedChange]
    let note: String?

    init(_ bands: [EQBandRecommendation]) {
        let chosen = bands.sorted { $0.prominenceDb > $1.prominenceDb }.prefix(4).sorted { $0.centerHz < $1.centerHz }
        var changes: [AdvisedChange] = []
        for (index, band) in chosen.enumerated() {
            let hz = Int(band.centerHz.rounded())
            func add(_ suffix: String, _ value: Double, _ reason: String) {
                guard let entry = OSCParameterTable.entry(plugin: OSCParameterTable.channelEQ, param: "peak_\(index + 1)_\(suffix)"),
                      let nearest = entry.nearest(value) else { return }
                changes.append(.init(param: entry.key, value: .number(nearest), unit: entry.unit, reason: reason))
            }
            if let on = OSCParameterTable.entry(plugin: OSCParameterTable.channelEQ, param: "peak_\(index + 1)_on") {
                changes.append(.init(param: on.key, value: .on(true), unit: on.unit, reason: "the band has to be on to be heard"))
            }
            add("frequency", band.centerHz, "a resonance at \(hz) Hz")
            add("gain", max(Self.deepestCutDb, band.gainDb), "it stands \((band.prominenceDb * 10).rounded() / 10) dB above its surroundings; the cut is at most 6 dB")
            add("q", band.q, band.resolutionLimited ? "the file only shows that it is at least this narrow" : "its measured width")
        }
        self.changes = changes
        note = changes.isEmpty ? nil : (bands.count > 4 ? "the \(bands.count - 4) weaker resonances are left out; " : "")
            + "these settings replace what Peak 1 to \(chosen.count) hold now; undo_parameters_verified puts it back"
    }
}
