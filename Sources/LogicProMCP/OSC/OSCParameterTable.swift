import Foundation

/// One plug-in parameter as Logic 13.0 shows it on its OSC plug-in pages, with every value it can take. All of
/// it was read from Logic (LB-157): the values are its own texts, never a formula.
struct SurfaceParameter: Sendable {
    struct Choice: Sendable, Equatable {
        /// Logic's text on the surface, at most eight letters.
        let text: String
        /// The name the plug-in window shows.
        let name: String
    }

    enum Scale: Sendable {
        /// What Logic shows at control 0, 1/(n-1), 2/(n-1) … 1; not a number where it was never read.
        case numbers([Double])
        case choices([Choice])
        case onOff
    }

    let key: String
    let surfaceName: String
    let unit: String
    let scale: Scale
    var aliases: [String] = []

    /// Logic's text as a value of this parameter: a number, a name, or true/false.
    func value(ofDisplay display: String) -> Any? {
        switch scale {
        case .numbers: return OSCDisplayValue.number(display)
        case .choices(let choices): return choices.first { $0.text == display }?.name
        case .onOff: return ["On": true, "Off": false][display]
        }
    }

    /// The value of this scale closest to `value`; nil for names and switches.
    func nearest(_ value: Double) -> Double? {
        guard case .numbers(let numbers) = scale else { return nil }
        return numbers.filter { !$0.isNaN }.min { abs($0 - value) < abs($1 - value) }
    }

    func wanted(_ value: Any) -> Result<OSCChannel.WantedValue, OSCChannel.RowRefusal> {
        func out(_ detail: String) -> Result<OSCChannel.WantedValue, OSCChannel.RowRefusal> {
            .failure(.init(status: "out_of_range", detail: detail))
        }
        switch scale {
        case .onOff:
            let on: Bool
            if JSONInspector.isBoolean(value), let flag = value as? Bool { on = flag }
            else if let number = JSONInspector.number(of: value), number == 0 || number == 1 { on = number == 1 }
            else { return out("\(key) is true or false") }
            return .success(.init(control: on ? 1 : 0, display: on ? "On" : "Off"))
        case .choices(let choices):
            let wanted = (value as? String).map(PluginParamIndexMap.normalized)
            guard let index = choices.firstIndex(where: {
                PluginParamIndexMap.normalized($0.name) == wanted || PluginParamIndexMap.normalized($0.text) == wanted
            }) else { return out("\(key) is one of \(choices.map(\.name).joined(separator: ", "))") }
            return .success(.init(control: Double(index) / Double(choices.count - 1), display: choices[index].text))
        case .numbers(let numbers):
            guard let number = JSONInspector.number(of: value), !JSONInspector.isBoolean(value) else { return out("\(key) is a number in \(unit)") }
            let read = numbers.filter { !$0.isNaN }, low = read.min() ?? 0, high = read.max() ?? 0
            guard (low...high).contains(number) else { return out("\(key) goes from \(Self.text(low)) to \(Self.text(high)) \(unit)") }
            guard let index = numbers.firstIndex(where: { abs($0 - number) < 1e-6 }) else {
                let below = read.filter { $0 < number }.max(), above = read.filter { $0 > number }.min()
                let beside = [below, above].compactMap { $0.map(Self.text) }.joined(separator: " and ")
                if let from = numbers.lastIndex(where: { $0 == below }), let to = numbers.firstIndex(where: { $0 == above }),
                   from < to, numbers[from...to].contains(where: \.isNaN) {
                    return .failure(.init(status: "between_steps", detail: "Logic's steps of \(key) between \(beside) \(unit) were not read: "
                        + "take one of these two, or a control value with unit \(OSCChannel.controlUnit)"))
                }
                return .failure(.init(status: "between_steps", detail: "\(key) has no \(Self.text(number)) \(unit): the steps beside it are \(beside)"))
            }
            // Several positions can show one number: the middle one of them.
            var last = index
            while last + 1 < numbers.count, abs(numbers[last + 1] - number) < 1e-6 { last += 1 }
            return .success(.init(control: Double((index + last) / 2) / Double(numbers.count - 1), display: nil, number: number))
        }
    }

    private static func text(_ value: Double) -> String { value == value.rounded() ? String(Int(value)) : String(value) }
}

/// The measured parameters by plug-in. A plug-in or a parameter that is not here is read and written by its
/// surface name and its 0…1 control value.
enum OSCParameterTable {
    static let compressor = "logic.stock.effect.compressor"
    static let channelEQ = "logic.stock.effect.channel_eq"
    /// The parameter that decides which others the plug-in has; a list writes it first.
    static let typeKey = "circuit_type"

    // train-d/m-141105/pairs.jsonl: slot 6 returned Off for types 1…6,
    // slot 8 for 1…4. Vintage FET/Opto gave no AutoGain pairs. Type 0
    // returned only 0dB and -12dB for slot 8. The #299 traces at 107.35 s
    // and 106.87 s confirm two failed zero writes apiece on Platinum Digital.
    enum CompressorCircuit {
        case platinumDigital, bothMeasured, releaseOnly, unknown

        init(_ name: String?) {
            guard let name, let type = OSCParameterTable.entry(plugin: OSCParameterTable.compressor, param: OSCParameterTable.typeKey),
                  case .success(let wanted) = type.wanted(name) else { self = .unknown; return }
            switch wanted.display {
            case "PltnDigt": self = .platinumDigital
            case "Studio A", "Studio T", "ClassicA", "VintageA": self = .bothMeasured
            case "VintageT", "VintgOpt": self = .releaseOnly
            default: self = .unknown
            }
        }

        var autoReleaseNote: String? {
            switch self {
            case .bothMeasured, .releaseOnly: return nil
            case .platinumDigital:
                return "Platinum Digital kept Auto Release On when OSC requested Off. Logic varies the release time automatically instead of holding the proposed duration."
            case .unknown:
                return "The circuit type is unknown, so Auto Release stays unchanged. If it is On, Logic varies the release time automatically instead of holding the proposed duration."
            }
        }

        var autoGainNote: String? {
            switch self {
            case .bothMeasured: return nil
            case .platinumDigital:
                return "Platinum Digital kept Auto Gain at −12 dB when OSC requested Off. The proposed make-up gain is a manual adjustment and cannot predict the total gain."
            case .releaseOnly, .unknown:
                return "Auto Gain Off is unverified for this circuit. Auto Gain stays unchanged, so the manual make-up setting alone cannot predict the total gain."
            }
        }

        // Missing measurements alone do not veto an explicit user request.
        func refusalForOff(_ key: String) -> String? {
            guard self == .platinumDigital else { return nil }
            switch key {
            case "auto_release": return autoReleaseNote
            case "auto_gain": return autoGainNote
            default: return nil
            }
        }
    }

    /// Parameters the plug-in window has and Logic's OSC pages do not.
    static let notOnSurface: [String: [String]] = [compressor: ["Input Gain", "Output Gain"]]

    struct StartValue: Sendable {
        let position: Int
        let name: String
        let control: Double
        let display: String
    }

    static func entry(plugin: String, surfaceName: String) -> SurfaceParameter? {
        let name = PluginParamIndexMap.normalized(surfaceName)
        return parameters[plugin]?.first { PluginParamIndexMap.normalized($0.surfaceName) == name }
    }

    /// By key, surface name or another name of it, white space and case aside.
    static func entry(plugin: String, param: String) -> SurfaceParameter? {
        let name = PluginParamIndexMap.normalized(param)
        return parameters[plugin]?.first { entry in
            ([entry.key, entry.surfaceName] + entry.aliases).contains { PluginParamIndexMap.normalized($0) == name }
        }
    }

    /// Why a parameter the plug-in has cannot be reached here; nil for a name nobody knows.
    static func absence(plugin: String, param: String) -> String? {
        let name = PluginParamIndexMap.normalized(param.replacingOccurrences(of: "_", with: " "))
        if let missing = notOnSurface[plugin]?.first(where: { PluginParamIndexMap.normalized($0) == name }) {
            return "Logic does not put \(missing) on its OSC pages; get_param_verified reads it in the plug-in window"
        }
        return entry(plugin: plugin, param: param).map { "the plug-in does not show \($0.surfaceName) in its present state" }
    }
}
