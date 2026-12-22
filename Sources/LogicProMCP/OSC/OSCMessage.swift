import Foundation

/// One OSC 1.0 argument. Logic's TouchOSC surface sends floats for controls and strings for the
/// display values it renders next to them.
enum OSCArgument: Equatable, Sendable {
    case int(Int32)
    case float(Float)
    case string(String)
    case blob(Data)
    case bool(Bool)
    case null

    var number: Double? {
        switch self {
        case .int(let value): Double(value)
        case .float(let value): Double(value)
        case .bool(let value): value ? 1 : 0
        case .string, .blob, .null: nil
        }
    }

    var text: String? {
        if case .string(let value) = self { return value }
        return nil
    }
}

struct OSCMessage: Equatable, Sendable {
    let address: String
    let arguments: [OSCArgument]

    /// What this message says about the surface's state. Logic 13 fills a slot that holds nothing
    /// with a placeholder: "--" for an insert, plug-in or send name and "-" for a parameter name
    /// (captured from the LogicTouch surface, #1906). Those become "", the empty value every reader
    /// already knows. Any other address keeps its text: a track may really be named "--".
    var stateArguments: [OSCArgument] {
        guard case .string(let text)? = arguments.first, let placeholder = Self.emptyPlaceholder(address),
              text.trimmingCharacters(in: .whitespaces) == placeholder else { return arguments }
        return [.string("")] + arguments.dropFirst()
    }

    private static func emptyPlaceholder(_ address: String) -> String? {
        guard let last = address.split(separator: "/").last.map(String.init) else { return nil }
        switch last.trimmingCharacters(in: .decimalDigits) {
        case "insertname", "pluginname", "sendname": return "--"
        case "parname": return "-"
        default: return nil
        }
    }
}

enum OSCCodecError: Error, Equatable {
    case truncated
    case malformedString
    case unsupportedTypeTag(Character)
}

/// Minimal OSC 1.0 wire format: messages, nested bundles, and the i/f/s/b/T/F/N/I tags.
enum OSCCodec {
    static func encode(_ message: OSCMessage) -> Data {
        var tags = ","
        var payload = Data()
        for argument in message.arguments {
            switch argument {
            case .int(let value):
                tags += "i"
                payload.append(bigEndian: UInt32(bitPattern: value))
            case .float(let value):
                tags += "f"
                payload.append(bigEndian: value.bitPattern)
            case .string(let value):
                tags += "s"
                payload.append(paddedString(value))
            case .blob(let value):
                tags += "b"
                payload.append(bigEndian: UInt32(value.count))
                payload.append(value)
                payload.append(Data(count: (4 - value.count % 4) % 4))
            case .bool(let value):
                tags += value ? "T" : "F"
            case .null:
                tags += "N"
            }
        }
        return paddedString(message.address) + paddedString(tags) + payload
    }

    /// Every message in a packet, bundles flattened in order.
    static func decode(_ data: Data) throws -> [OSCMessage] {
        let bytes = [UInt8](data)
        return try decode(bytes[...])
    }

    private static func decode(_ bytes: ArraySlice<UInt8>) throws -> [OSCMessage] {
        var cursor = bytes.startIndex
        let first = try readString(bytes, &cursor)
        if first == "#bundle" {
            cursor += 8 // time tag
            var messages: [OSCMessage] = []
            while cursor < bytes.endIndex {
                let size = Int(try readUInt32(bytes, &cursor))
                guard size >= 0, cursor + size <= bytes.endIndex else { throw OSCCodecError.truncated }
                messages += try decode(bytes[cursor..<(cursor + size)])
                cursor += size
            }
            return messages
        }
        guard cursor < bytes.endIndex, bytes[cursor] == UInt8(ascii: ",") else {
            return [OSCMessage(address: first, arguments: [])]
        }
        let tags = try readString(bytes, &cursor)
        var arguments: [OSCArgument] = []
        for tag in tags.dropFirst() {
            switch tag {
            case "i": arguments.append(.int(Int32(bitPattern: try readUInt32(bytes, &cursor))))
            case "f": arguments.append(.float(Float(bitPattern: try readUInt32(bytes, &cursor))))
            case "s": arguments.append(.string(try readString(bytes, &cursor)))
            case "b":
                let size = Int(try readUInt32(bytes, &cursor))
                guard cursor + size <= bytes.endIndex else { throw OSCCodecError.truncated }
                arguments.append(.blob(Data(bytes[cursor..<(cursor + size)])))
                cursor += (size + 3) / 4 * 4
            case "T": arguments.append(.bool(true))
            case "F": arguments.append(.bool(false))
            case "N", "I": arguments.append(.null)
            default:
                // An unknown tag has an unknown width; every later argument would be misread.
                throw OSCCodecError.unsupportedTypeTag(tag)
            }
        }
        return [OSCMessage(address: first, arguments: arguments)]
    }

    private static func paddedString(_ value: String) -> Data {
        var data = Data(value.utf8)
        data.append(0)
        data.append(Data(count: (4 - data.count % 4) % 4))
        return data
    }

    private static func readString(_ bytes: ArraySlice<UInt8>, _ cursor: inout Int) throws -> String {
        guard let end = bytes[cursor...].firstIndex(of: 0) else { throw OSCCodecError.malformedString }
        guard let value = String(bytes: bytes[cursor..<end], encoding: .utf8) else {
            throw OSCCodecError.malformedString
        }
        cursor += (end - cursor) / 4 * 4 + 4
        return value
    }

    private static func readUInt32(_ bytes: ArraySlice<UInt8>, _ cursor: inout Int) throws -> UInt32 {
        guard cursor + 4 <= bytes.endIndex else { throw OSCCodecError.truncated }
        let value = bytes[cursor..<(cursor + 4)].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        cursor += 4
        return value
    }
}

private extension Data {
    mutating func append(bigEndian value: UInt32) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }
}

/// Reads the number out of a value Logic renders on the surface ("250", "1.20k", "-3.0 dB",
/// "2.500sec", "-∞", and "-oo dB" for a silent send). kHz becomes Hz and seconds become milliseconds so a reading compares
/// directly with a request in the base unit. Returns nil when there is no number.
enum OSCDisplayValue {
    static func number(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if ["-∞", "-inf", "-oo"].contains(where: trimmed.hasPrefix) { return -.infinity }
        guard let range = trimmed.range(of: #"[-+]?\d+(?:[.,]\d+)?"#, options: .regularExpression),
              let value = Double(trimmed[range].replacingOccurrences(of: ",", with: ".")) else {
            return nil
        }
        let tail = trimmed[range.upperBound...].trimmingCharacters(in: .whitespaces).lowercased()
        if tail.hasPrefix("k") { return value * 1_000 }
        if tail.range(of: #"^(s|sec|secs|seconds)\b"#, options: .regularExpression) != nil { return value * 1_000 }
        return value
    }
}
