// Ported from logicxkit (https://github.com/phierceweb/logicxkit, Apache-2.0), modified.
// Source: src/logicxkit/logic/services/mixer/smart_controls.py at 6713ad3, with the binary plist
// read and write it relies on (CPython `plistlib` FMT_BINARY) reproduced so the rewritten Smart
// Control archive is the same bytes logicxkit writes.
import Foundation

/// A binary property list as an object graph with identity, the way CPython's `plistlib` holds
/// one: every object the file references once is one node (so an archive's shared containers and
/// UIDs stay shared), and writing dedups strings, numbers and data by value and everything else
/// by node — `plistlib.dumps(..., fmt=FMT_BINARY)` with its default sorted keys.
struct BinaryPlist {
    enum Node: Equatable {
        case null
        case bool(Bool)
        case int(Int64)
        case real(Double)
        case date(Double)
        case data([UInt8])
        case string(String)
        case uid(UInt64)
        case array([Int])
        case dict([(String, Int)])

        static func == (a: Node, b: Node) -> Bool {
            switch (a, b) {
            case (.null, .null): return true
            case let (.bool(x), .bool(y)): return x == y
            case let (.int(x), .int(y)): return x == y
            case let (.real(x), .real(y)), let (.date(x), .date(y)): return x == y
            case let (.data(x), .data(y)): return x == y
            case let (.string(x), .string(y)): return Array(x.unicodeScalars) == Array(y.unicodeScalars)
            case let (.uid(x), .uid(y)): return x == y
            case let (.array(x), .array(y)): return x == y
            case let (.dict(x), .dict(y)): return x.count == y.count && zip(x, y).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
            default: return false
            }
        }
    }

    struct Malformed: Error {}

    var nodes: [Node]
    var top: Int

    // MARK: - Read (plistlib `_BinaryPlistParser`)

    init(_ b: [UInt8]) throws {
        guard b.count >= 40, Array(b[0..<8]) == Array("bplist00".utf8) else { throw Malformed() }
        let t = b.count - 32
        let offsetSize = Int(b[t + 6]), refSize = Int(b[t + 7])
        let count = try Self.be(b, t + 8, 8), topRef = try Self.be(b, t + 16, 8), table = try Self.be(b, t + 24, 8)
        guard offsetSize > 0, refSize > 0, count > 0, count < 1 << 24, topRef < count,
              table + count * offsetSize <= t else { throw Malformed() }
        let offsets = try (0..<count).map { try Self.be(b, table + $0 * offsetSize, offsetSize) }
        var reader = Reader(b: b, offsets: offsets, refSize: refSize, made: [Int?](repeating: nil, count: count), nodes: [])
        let root = try reader.read(topRef, depth: 0)
        nodes = reader.nodes
        top = root
    }

    private struct Reader {
        let b: [UInt8]
        let offsets: [Int]
        let refSize: Int
        var made: [Int?]
        var nodes: [Node]

        func size(_ low: Int, _ at: inout Int) throws -> Int {
            guard low == 0xF else { return low }
            guard at < b.count, b[at] & 0xF0 == 0x10 else { throw Malformed() }
            let n = 1 << Int(b[at] & 0x3)
            let v = try BinaryPlist.be(b, at + 1, n)
            at += 1 + n
            return v
        }

        mutating func read(_ ref: Int, depth: Int) throws -> Int {
            guard ref < offsets.count, depth < 512 else { throw Malformed() }
            if let id = made[ref] { return id }
            var at = offsets[ref]
            guard at < b.count else { throw Malformed() }
            let token = b[at], high = token & 0xF0, low = Int(token & 0x0F)
            at += 1
            let bytes = b
            func take(_ n: Int) throws -> [UInt8] {
                guard n >= 0, at + n <= bytes.count else { throw Malformed() }
                defer { at += n }
                return Array(bytes[at..<(at + n)])
            }
            let node: Node
            switch token {
            case 0x00: node = .null
            case 0x08: node = .bool(false)
            case 0x09: node = .bool(true)
            case 0x0F: node = .data([])
            case 0x22:
                node = .real(Double(Float(bitPattern: UInt32(BinaryPlist.bits(try take(4))))))
            // A negative real or date has its sign bit set: the bits are unsigned, never a bounded Int.
            case 0x23: node = .real(Double(bitPattern: BinaryPlist.bits(try take(8))))
            case 0x33: node = .date(Double(bitPattern: BinaryPlist.bits(try take(8))))
            default:
                switch high {
                case 0x10:
                    guard low <= 3 else { throw Malformed() }        // 16-byte ints: not in an archive Logic writes
                    let raw = try take(1 << low)
                    var v: UInt64 = 0
                    for x in raw { v = v << 8 | UInt64(x) }
                    node = .int(low == 3 ? Int64(bitPattern: v) : Int64(v))
                case 0x40: node = .data(try take(try size(low, &at)))
                case 0x50:
                    let raw = try take(try size(low, &at))
                    guard raw.allSatisfy({ $0 < 0x80 }) else { throw Malformed() }
                    node = .string(String(decoding: raw, as: UTF8.self))
                case 0x60:
                    let raw = try take(try size(low, &at) * 2)
                    let units = stride(from: 0, to: raw.count, by: 2).map { UInt16(raw[$0]) << 8 | UInt16(raw[$0 + 1]) }
                    let s = String(decoding: units, as: UTF16.self)
                    guard Array(s.utf16) == units else { throw Malformed() }   // a lone surrogate: plistlib refuses it
                    node = .string(s)
                case 0x80:
                    let raw = try take(low + 1)
                    var v: UInt64 = 0
                    for x in raw { v = v << 8 | UInt64(x) }
                    node = .uid(v)
                case 0xA0:
                    let n = try size(low, &at)
                    let refs = try (0..<n).map { try BinaryPlist.be(b, at + $0 * refSize, refSize) }
                    let id = nodes.count
                    nodes.append(.array([]))
                    made[ref] = id
                    var items: [Int] = []
                    for r in refs { items.append(try read(r, depth: depth + 1)) }
                    nodes[id] = .array(items)
                    return id
                case 0xD0:
                    let n = try size(low, &at)
                    let keys = try (0..<n).map { try BinaryPlist.be(b, at + $0 * refSize, refSize) }
                    let vals = try (0..<n).map { try BinaryPlist.be(b, at + (n + $0) * refSize, refSize) }
                    let id = nodes.count
                    nodes.append(.dict([]))
                    made[ref] = id
                    var items: [(String, Int)] = []
                    for (k, v) in zip(keys, vals) {
                        guard case .string(let key) = nodes[try read(k, depth: depth + 1)] else { throw Malformed() }
                        let value = try read(v, depth: depth + 1)
                        if let i = items.firstIndex(where: { Array($0.0.unicodeScalars) == Array(key.unicodeScalars) }) {
                            items[i].1 = value                       // a Python dict keeps one entry per key
                        } else {
                            items.append((key, value))
                        }
                    }
                    nodes[id] = .dict(items)
                    return id
                default: throw Malformed()
                }
            }
            let id = nodes.count
            nodes.append(node)
            made[ref] = id
            return id
        }
    }

    static func bits(_ b: [UInt8]) -> UInt64 { b.reduce(0) { $0 << 8 | UInt64($1) } }

    static func be(_ b: [UInt8], _ at: Int, _ n: Int) throws -> Int {
        guard at >= 0, n > 0, at + n <= b.count else { throw Malformed() }
        var v = 0
        for k in 0..<n {
            guard v < Int.max >> 8 else { throw Malformed() }
            v = v << 8 | Int(b[at + k])
        }
        return v
    }

    // MARK: - Graph edits

    mutating func add(_ node: Node) -> Int {
        nodes.append(node)
        return nodes.count - 1
    }

    func value(_ dict: Int, _ key: String) -> Int? {
        guard case .dict(let items) = nodes[dict] else { return nil }
        return items.first { Array($0.0.unicodeScalars) == Array(key.unicodeScalars) }?.1
    }

    mutating func set(_ dict: Int, _ key: String, _ value: Int) {
        guard case .dict(var items) = nodes[dict] else { return }
        if let i = items.firstIndex(where: { Array($0.0.unicodeScalars) == Array(key.unicodeScalars) }) {
            items[i].1 = value
        } else {
            items.append((key, value))
        }
        nodes[dict] = .dict(items)
    }

    // MARK: - Write (plistlib `_BinaryPlistWriter`, sort_keys=True)

    private enum Scalar: Hashable {
        case null, bool(Bool), int(Int64), real(Double), date(Double), data([UInt8]), string([UInt32])
    }

    private func scalarKey(_ node: Node) -> Scalar? {
        switch node {
        case .null: return .null
        case .bool(let v): return .bool(v)
        case .int(let v): return .int(v)
        case .real(let v): return .real(v)
        case .date(let v): return .date(v)
        case .data(let v): return .data(v)
        case .string(let s): return .string(s.unicodeScalars.map(\.value))
        case .uid, .array, .dict: return nil
        }
    }

    private static func sorted(_ items: [(String, Int)]) -> [(String, Int)] {
        items.sorted { a, b in
            let x = a.0.unicodeScalars.map(\.value), y = b.0.unicodeScalars.map(\.value)
            return x.lexicographicallyPrecedes(y)
        }
    }

    private static func countSize(_ n: Int) -> Int { n < 1 << 8 ? 1 : n < 1 << 16 ? 2 : n < 1 << 32 ? 4 : 8 }

    private static func putBE(_ out: inout [UInt8], _ v: UInt64, _ n: Int) {
        for k in (0..<n).reversed() { out.append(UInt8((v >> (8 * UInt64(k))) & 0xFF)) }
    }

    func serialized() throws -> [UInt8] {
        // A key is flattened as a string node of its own, deduped by value like any string.
        var keyNodes: [Int: [Int]] = [:]        // dict node -> its sorted keys' string node ids
        var extra = nodes
        var list: [Int] = []                    // flattened node ids, refnum order
        var byScalar: [Scalar: Int] = [:]
        var byNode: [Int: Int] = [:]

        func refnum(_ id: Int) -> Int? {
            if let s = scalarKey(extra[id]) { return byScalar[s] }
            return byNode[id]
        }

        func flatten(_ id: Int, depth: Int) throws {
            guard depth < 512 else { throw Malformed() }
            if let s = scalarKey(extra[id]) {
                if byScalar[s] != nil { return }
                byScalar[s] = list.count
            } else {
                if byNode[id] != nil { return }
                byNode[id] = list.count
            }
            list.append(id)
            switch extra[id] {
            case .dict(let items):
                let ordered = Self.sorted(items)
                var keys: [Int] = []
                for (k, _) in ordered {
                    extra.append(.string(k))
                    keys.append(extra.count - 1)
                }
                keyNodes[id] = keys
                for k in keys { try flatten(k, depth: depth + 1) }
                for (_, v) in ordered { try flatten(v, depth: depth + 1) }
            case .array(let items):
                for v in items { try flatten(v, depth: depth + 1) }
            default: break
            }
        }

        try flatten(top, depth: 0)
        let count = list.count
        let refSize = Self.countSize(count)
        var out = Array("bplist00".utf8)
        var offsets = [Int](repeating: 0, count: count)

        func writeSize(_ token: UInt8, _ n: Int) {
            if n < 15 { out.append(token | UInt8(n)); return }
            out.append(token | 0xF)
            if n < 1 << 8 { out.append(0x10); Self.putBE(&out, UInt64(n), 1) }
            else if n < 1 << 16 { out.append(0x11); Self.putBE(&out, UInt64(n), 2) }
            else if n < 1 << 32 { out.append(0x12); Self.putBE(&out, UInt64(n), 4) }
            else { out.append(0x13); Self.putBE(&out, UInt64(n), 8) }
        }

        for (ref, id) in list.enumerated() {
            offsets[ref] = out.count
            switch extra[id] {
            case .null: out.append(0x00)
            case .bool(let v): out.append(v ? 0x09 : 0x08)
            case .int(let v):
                if v < 0 { out.append(0x13); Self.putBE(&out, UInt64(bitPattern: v), 8) }
                else if v < 1 << 8 { out.append(0x10); Self.putBE(&out, UInt64(v), 1) }
                else if v < 1 << 16 { out.append(0x11); Self.putBE(&out, UInt64(v), 2) }
                else if v < 1 << 32 { out.append(0x12); Self.putBE(&out, UInt64(v), 4) }
                else { out.append(0x13); Self.putBE(&out, UInt64(v), 8) }
            case .real(let v): out.append(0x23); Self.putBE(&out, v.bitPattern, 8)
            case .date(let v): out.append(0x33); Self.putBE(&out, v.bitPattern, 8)
            case .data(let v): writeSize(0x40, v.count); out += v
            case .string(let s):
                if s.unicodeScalars.allSatisfy({ $0.value < 0x80 }) {
                    let a = Array(s.utf8)
                    writeSize(0x50, a.count); out += a
                } else {
                    let u = Array(s.utf16)
                    writeSize(0x60, u.count)
                    for x in u { Self.putBE(&out, UInt64(x), 2) }
                }
            case .uid(let v):
                if v < 1 << 8 { out.append(0x80); Self.putBE(&out, v, 1) }
                else if v < 1 << 16 { out.append(0x81); Self.putBE(&out, v, 2) }
                else if v < 1 << 32 { out.append(0x83); Self.putBE(&out, v, 4) }
                else { out.append(0x87); Self.putBE(&out, v, 8) }
            case .array(let items):
                writeSize(0xA0, items.count)
                for v in items {
                    guard let r = refnum(v) else { throw Malformed() }
                    Self.putBE(&out, UInt64(r), refSize)
                }
            case .dict(let items):
                let ordered = Self.sorted(items)
                guard let keys = keyNodes[id], keys.count == ordered.count else { throw Malformed() }
                writeSize(0xD0, ordered.count)
                for k in keys {
                    guard let r = refnum(k) else { throw Malformed() }
                    Self.putBE(&out, UInt64(r), refSize)
                }
                for (_, v) in ordered {
                    guard let r = refnum(v) else { throw Malformed() }
                    Self.putBE(&out, UInt64(r), refSize)
                }
            }
        }
        guard let topRef = refnum(top) else { throw Malformed() }
        let tableAt = out.count
        let offsetSize = Self.countSize(tableAt)
        for o in offsets { Self.putBE(&out, UInt64(o), offsetSize) }
        out += [0, 0, 0, 0, 0, 0, UInt8(offsetSize), UInt8(refSize)]
        Self.putBE(&out, UInt64(count), 8)
        Self.putBE(&out, UInt64(topRef), 8)
        Self.putBE(&out, UInt64(tableAt), 8)
        return out
    }
}
