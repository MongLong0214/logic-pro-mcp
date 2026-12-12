import Foundation

enum ScoreEvents {
    static func p95(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        return values.sorted()[(95 * values.count - 1) / 100]
    }

    /// Sparse ordered assignment. Each edge extends the best chain ending
    /// strictly before its candidate. Insert a row only after querying it,
    /// so a reference observation cannot be used twice.
    static func match(_ r: [Double], _ y: [Double], limit: Double) -> [(Int, Int)] {
        guard !r.isEmpty, !y.isEmpty else { return [] }
        struct Chain {
            let i, j, parent, count: Int
            let cost: Double
        }
        var chains = [Chain(i: -1, j: -1, parent: 0, count: 0, cost: 0)]
        var best = Array(repeating: 0, count: y.count + 1)
        func better(_ a: Int, _ b: Int) -> Int {
            if chains[a].count != chains[b].count { return chains[a].count > chains[b].count ? a : b }
            return chains[a].cost < chains[b].cost ? a : b
        }
        func prefix(_ end: Int) -> Int {
            var j = end, result = 0
            while j > 0 {
                result = better(best[j], result)
                j -= j & -j
            }
            return result
        }
        var start = 0
        for i in r.indices {
            while start < y.count && y[start] < r[i] - limit { start += 1 }
            let first = chains.count
            var j = start
            while j < y.count && y[j] <= r[i] + limit {
                let parent = prefix(j)
                chains.append(Chain(i: i, j: j, parent: parent, count: chains[parent].count + 1,
                                    cost: chains[parent].cost + abs(y[j] - r[i])))
                j += 1
            }
            for index in first..<chains.count {
                var k = chains[index].j + 1
                while k < best.count {
                    best[k] = better(index, best[k])
                    k += k & -k
                }
            }
        }
        var result = [(Int, Int)]()
        var cursor = prefix(y.count)
        while cursor != 0 {
            let node = chains[cursor]
            result.append((node.i, node.j))
            cursor = node.parent
        }
        return result.reversed()
    }
}

struct ScoreAttacks {
    var flux = [Double]()
    private var power = [Double]()
    private var previous = Array(repeating: 0.0, count: 118)

    mutating func observe(_ bands: [Double]) {
        var increase = 0.0
        var energy = 0.0
        for i in bands.indices {
            let amplitude = sqrt(bands[i])
            increase += max(0, amplitude - previous[i])
            previous[i] = amplitude
            energy += bands[i]
        }
        flux.append(increase)
        power.append(energy)
    }

    func detect(referenceMaximum: Double) -> [Double] {
        func median(_ values: [Double]) -> Double {
            let sorted = values.sorted()
            return (sorted[(sorted.count - 1) / 2] + sorted[sorted.count / 2]) / 2
        }
        var possible = [Int]()
        for i in flux.indices where flux[i] > 0 && flux[i] >= 0.08 * referenceMaximum {
            if i > 0 && flux[i-1] >= flux[i] { continue }
            if i+1 < flux.count && flux[i+1] > flux[i] { continue }
            let window = flux[max(0, i-20)..<min(flux.count, i+21)]
            let m = median(Array(window))
            let deviation = median(window.map { abs($0 - m) })
            guard flux[i] >= m + 4 * deviation else { continue }
            let before = power[max(0, i-5)..<i].reduce(0, +)
            let after = power[(i+1)..<min(power.count, i+6)].reduce(0, +)
            if after >= before * 0.25 { possible.append(i) }
        }
        var taken = Set<Int>()
        var result = [Double]()
        for i in possible.sorted(by: { flux[$0] == flux[$1] ? $0 < $1 : flux[$0] > flux[$1] }) {
            if taken.contains(i) { continue }
            taken.formUnion((i-5)...(i+5))
            result.append(Double(i * 240))
        }
        return result.sorted()
    }

    func compare(to candidate: Self, boundaries: [Int], bars: inout [ScoreMeasurement.Bar]) {
        let maximum = flux.max() ?? 0
        let r = detect(referenceMaximum: maximum)
        let y = candidate.detect(referenceMaximum: maximum)
        let pairs = ScoreEvents.match(r, y, limit: 960)
        let matched = Set(pairs.map { $0.1 })
        let targets = Dictionary(uniqueKeysWithValues: pairs)
        var times = Array(repeating: [Double](), count: bars.count)
        var bar = 0
        for i in r.indices {
            while Int(r[i]) >= boundaries[bar+1] { bar += 1 }
            if let j = targets[i] {
                bars[bar].matchedAttacks += 1
                times[bar].append(abs(y[j] - r[i]) / 48)
            } else { bars[bar].missingAttacks.append(Int(r[i])) }
        }
        bar = 0
        for j in y.indices where !matched.contains(j) {
            while Int(y[j]) >= boundaries[bar+1] { bar += 1 }
            bars[bar].extraAttacks.append(Int(y[j]))
        }
        for index in bars.indices {
            let hits = 2 * bars[index].matchedAttacks
            let total = hits + bars[index].extraAttacks.count + bars[index].missingAttacks.count
            bars[index].onsetF1 = total == 0 ? 1 : Double(hits) / Double(total)
            bars[index].timingMS = ScoreEvents.p95(times[index]) ?? 0
        }
    }
}

struct ScorePartials {
    private struct Track {
        var pitch: Double
        var observations: [(bar: Int, cents: Double?)] = []
    }
    private var active = [Track]()
    private var observations = 0
    private var errors: [[Double]]
    private var missing: [Int]

    init(count: Int) {
        errors = Array(repeating: [], count: count)
        missing = Array(repeating: 0, count: count)
    }

    mutating func observe(_ r: [Double], _ y: [Double], bar: Int) throws {
        // Bound pathological broadband input before allocating assignment edges.
        observations += r.count
        guard max(r.count, y.count) <= 1024, observations <= 8_000_000 else {
            throw ScoreMeasurement.Failure.resource
        }
        let reference = r.map { 1200 * log2($0) }
        let candidate = y.map { 1200 * log2($0) }
        let links = ScoreEvents.match(active.map(\.pitch), reference, limit: 50)
        let matched = ScoreEvents.match(reference, candidate, limit: 50)
        var next = reference.map { Track(pitch: $0) }
        var errorsByPeak = Array<Double?>(repeating: nil, count: r.count)
        for (i, j) in matched { errorsByPeak[i] = abs(reference[i] - candidate[j]) }
        for (old, new) in links {
            swap(&next[new].observations, &active[old].observations)
        }
        for i in next.indices { next[i].observations.append((bar, errorsByPeak[i])) }
        let finished = active
        active = next
        for track in finished { close(track) }
    }

    private mutating func close(_ track: Track) {
        let points = track.observations
        guard points.count >= 20 else { return }
        var gaps = [Int: Int]()
        var hits = 0
        for (bar, error) in points {
            if let error {
                errors[bar].append(error)
                hits += 1
            } else { gaps[bar, default: 0] += 1 }
        }
        if 10 * hits < 9 * points.count {
            for bar in gaps.keys { missing[bar] += 1 }
        }
    }

    mutating func finish(_ bars: inout [ScoreMeasurement.Bar]) {
        let finished = active
        active.removeAll()
        for track in finished { close(track) }
        for i in bars.indices {
            bars[i].missingPartials = missing[i]
            bars[i].pitchCents = ScoreEvents.p95(errors[i])
        }
    }
}
