import Accelerate
import Foundation

/// BS.1770-5, Annexes 1 and 2, stereo at exactly 48 kHz.
struct ScoreLoudness {
    struct Result {
        let integrated: Double
        let ungated: Bool
        let truePeak: Double
        let local: [Double]
    }

    private struct Biquad {
        let coefficients: [Double]
        var previous = [0.0, 0.0]
        var output = [0.0, 0.0]

        mutating func filter(_ samples: [Double]) -> [Double] {
            let x = previous + samples
            var y = output + Array(repeating: 0.0, count: samples.count)
            vDSP_deq22D(x, 1, coefficients, &y, 1, vDSP_Length(samples.count))
            previous = Array(x.suffix(2))
            output = Array(y.suffix(2))
            return Array(y.dropFirst(2))
        }
    }

    private struct Channel {
        var shelf = Biquad(coefficients: [
            1.53512485958697, -2.69169618940638, 1.19839281085285,
            -1.69065929318241, 0.73248077421585
        ])
        var highPass = Biquad(coefficients: [1, -2, 1, -1.99004745483398, 0.99007225036621])
        var history = Array(repeating: 0.0, count: 11)
        var peak = 0.0

        // Annex 2 four-phase interpolator in units of 1/8192. The other two
        // phases follow by symmetry. Floating point needs no headroom shift.
        static let phases: [[Double]] = {
            let a = [14, 90, -161, 272, -487, 1125, 7964, -838, 390, -218, 122, -68]
            let b = [-239, 240, -424, 730, -1364, 3810, 6388, -1641, 832, -477, 271, -155]
            return [a, b, Array(a.reversed()), Array(b.reversed())].map { $0.map { Double($0) / 8192 } }
        }()

        mutating func process(_ samples: [Double], final: Bool) -> [Double] {
            var x = history + samples
            history = Array(x.suffix(11))
            if final { x += Array(repeating: 0, count: 11) }
            let n = x.count - 11
            var interpolated = Array(repeating: 0.0, count: n)
            for phase in Self.phases {
                vDSP_desampD(x, 1, phase, &interpolated, vDSP_Length(n), 12)
                var maximum = 0.0
                vDSP_maxmgvD(interpolated, 1, &maximum, vDSP_Length(n))
                peak = max(peak, maximum)
            }
            return highPass.filter(shelf.filter(samples))
        }
    }

    private var channels = [Channel(), Channel()]
    private var total = 0.0
    private var processed = 0
    private var first = 0
    private let count: Int
    let centers: [Int]
    private var energies: [Double]
    private var integratedBlocks = [Double]()
    private var recent = [Double]()

    /// Include the regular full blocks and one centred, zero-padded local
    /// observation for each bar lacking a block. Only full blocks enter the gate.
    init(count: Int, boundaries: [Int]) {
        self.count = count
        var points = [Int]()
        var center = 9600
        for (start, end) in zip(boundaries, boundaries.dropFirst()) {
            let before = points.count
            while center < end && center + 9600 <= boundaries.last! {
                points.append(center)
                center += 4800
            }
            if points.count == before { points.append((start + end) / 2) }
        }
        centers = points
        energies = Array(repeating: 0, count: points.count)
    }

    // Input blocks are multiples of 100 ms, except for the last.
    mutating func consume(_ samples: ScorePCM.Block) {
        let n = samples[0].count
        let end = processed + n
        var power = Array(repeating: 0.0, count: n)
        for ch in 0..<2 {
            let k = channels[ch].process(samples[ch], final: end == count)
            vDSP_vmaD(k, 1, k, 1, power, 1, &power, 1, vDSP_Length(n))
        }
        power.withUnsafeBufferPointer { buffer in
            func sum(_ start: Int, _ length: Int) -> Double {
                var s = 0.0
                vDSP_sveD(buffer.baseAddress! + start, 1, &s, vDSP_Length(length))
                return s
            }
            total += sum(0, n)
            for start in stride(from: 0, to: n, by: 4800) where start + 4800 <= n {
                recent.append(sum(start, 4800))
                if recent.count == 4 {
                    integratedBlocks.append(recent.reduce(0, +) / 19_200)
                    recent.removeFirst()
                }
            }
            for i in first..<centers.count {
                let lo = max(processed, centers[i] - 9600)
                let hi = min(end, centers[i] + 9600)
                if lo >= end { break }
                if hi > lo { energies[i] += sum(lo - processed, hi - lo) / 19_200 }
                if centers[i] + 9600 <= end { first = i + 1 }
            }
        }
        processed = end
    }

    func result() throws -> Result {
        guard processed == count, count > 0 else { throw ScoreMeasurement.Failure.incomplete }
        func level(_ energy: Double) -> Double { -0.691 + 10 * log10(max(1e-12, energy)) }
        let absolute = integratedBlocks.filter { level($0) > -70 }
        let threshold = absolute.reduce(0, +) / Double(max(1, absolute.count)) / 10
        let gated = absolute.filter { $0 > threshold }
        let power = gated.isEmpty ? total / Double(count) : gated.reduce(0, +) / Double(gated.count)
        let peak = max(channels[0].peak, channels[1].peak)
        return Result(integrated: level(power), ungated: gated.isEmpty,
                      truePeak: 20 * log10(max(1e-6, peak)), local: energies.map(level))
    }
}
