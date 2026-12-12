import Accelerate
import Foundation

struct ScoreDistance {
    var weight = 0.0
    var weightedError = 0.0
    var db: Double? { weight > 0 ? sqrt(weightedError / weight) : nil }

    mutating func add(_ other: ScoreDistance) {
        weight += other.weight
        weightedError += other.weightedError
    }

    static func compare(_ reference: [Double], _ candidate: [Double]) -> Self {
        let maximum = max(reference.max() ?? 0, candidate.max() ?? 0)
        let cutoff = max(1e-9, 1e-5 * maximum)
        var result = Self()
        for i in reference.indices {
            let r = reference[i], y = candidate[i]
            let p = max(r, y)
            if p < cutoff { continue }
            let w = sqrt(p)
            let e = 10 * log10(max(1e-10, r) / max(1e-10, y))
            result.weight += w
            result.weightedError += w * e * e
        }
        return result
    }
}

/// Reuse one FFT workspace per window. Only compact observations survive a hop.
final class ScoreSpectrum {
    struct Frame {
        let bands: [Double]
        let peaks: [Double]
    }

    private let setup: FFTSetupD
    private let n: Int
    private let logN: vDSP_Length
    private let window: [Double]
    private let edges: [Int]
    private let scale: Double
    private var real, imag, weighted, power: [Double]

    init(_ size: Int) throws {
        let exponent = vDSP_Length(size.trailingZeroBitCount)
        guard size == 1024 || size == 8192,
              let setup = vDSP_create_fftsetupD(exponent, FFTRadix(kFFTRadix2)) else {
            throw ScoreMeasurement.Failure.invalidMeasurement
        }
        self.setup = setup
        logN = exponent
        n = size
        let hann = (0..<size).map { 0.5 - 0.5 * cos(2 * .pi * Double($0) / Double(size - 1)) }
        window = hann
        // The packed vDSP real transform returns twice the DFT.
        scale = 0.5 / (Double(size) * hann.reduce(0) { $0 + $1 * $1 })
        var bins = [0]
        for j in 1...58 {
            let freq = 25 * exp2(Double(j) / 6)
            bins.append(Int(ceil(freq * Double(size) / 48_000)))
        }
        edges = bins + [size / 2 + 1]
        real = Array(repeating: 0, count: size / 2)
        imag = real
        weighted = Array(repeating: 0, count: size)
        power = Array(repeating: 0, count: size / 2 + 1)
    }

    deinit { vDSP_destroy_fftsetupD(setup) }

    func frame(_ samples: ScorePCM.Block, center: Int, tonal: Bool) -> Frame {
        let half = n / 2
        var bands = Array(repeating: 0.0, count: 118)
        var combined = tonal ? Array(repeating: 0.0, count: half + 1) : []
        for channel in 0..<2 {
            samples[channel].withUnsafeBufferPointer { data in
                vDSP_vmulD(data.baseAddress! + (center - half), 1, window, 1, &weighted, 1, vDSP_Length(n))
            }
            real.withUnsafeMutableBufferPointer { rp in
                imag.withUnsafeMutableBufferPointer { ip in
                    var split = DSPDoubleSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
                    weighted.withUnsafeBufferPointer { input in
                        input.baseAddress!.withMemoryRebound(to: DSPDoubleComplex.self, capacity: half) {
                            vDSP_ctozD($0, 2, &split, 1, vDSP_Length(half))
                        }
                    }
                    vDSP_fft_zripD(setup, &split, 1, logN, FFTDirection(kFFTDirection_Forward))
                    vDSP_zvmagsD(&split, 1, &power, 1, vDSP_Length(half))
                    power[0] = rp[0] * rp[0] / 2
                    power[half] = ip[0] * ip[0] / 2
                }
            }
            power.withUnsafeBufferPointer { p in
                for i in 0..<59 where edges[i+1] > edges[i] {
                    var sum = 0.0
                    vDSP_sveD(p.baseAddress! + edges[i], 1, &sum, vDSP_Length(edges[i+1] - edges[i]))
                    bands[59 * channel + i] = sum * scale
                }
            }
            if tonal { vDSP_vaddD(combined, 1, power, 1, &combined, 1, vDSP_Length(half + 1)) }
        }
        return Frame(bands: bands, peaks: tonal ? peaks(combined) : [])
    }

    private func peaks(_ power: [Double]) -> [Double] {
        var maximum = 0.0
        vDSP_maxvD(power, 1, &maximum, vDSP_Length(power.count))
        guard maximum > 0 else { return [] }
        let threshold = maximum * pow(10, -1.8)
        var frequencies = [Double]()
        for i in 1..<(power.count - 1) where power[i] >= threshold {
            guard power[i] > power[i-1], power[i] >= power[i+1] else { continue }
            let a = log(max(1e-30, power[i-1]))
            let b = log(max(1e-30, power[i]))
            let c = log(max(1e-30, power[i+1]))
            let offset = (a - c) * 0.5 / (a - 2 * b + c)
            frequencies.append((Double(i) + offset) * 48_000 / Double(n))
        }
        return frequencies
    }
}
