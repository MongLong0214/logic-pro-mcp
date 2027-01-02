import Accelerate
import AVFoundation
import Foundation

/// Fundamental of one sustained, monophonic note: McLeod normalized square
/// difference per 80 ms window, parabolic sub-sample peak, 80...1000 Hz, clarity
/// >= 0.93, equal pitch (10 cents) over every window. Windows without a clear
/// period are left out at the two ends only, up to 30% together: a pitch shift
/// ends a note with a splice (13.0.1, 0.44 s into a 0.55 s note). Silence, noise, clipping,
/// glides, vibrato wider than 10 cents and two voices read as nil. The common
/// period of a chord (440 and 660 Hz repeat 220 times a second) carries no energy
/// of its own, so a period without a fundamental is refused: a note whose
/// fundamental is missing is refused with it. Limit: a second voice an octave, or
/// any integer multiple, above the note cannot be told from its partials.
/// `minimumFit` is the lowest clarity over the windows.
struct FlexPitchTone: Encodable {
    let hz: Double
    let minimumFit: Double
    let windows: Int

    private static let clarity = 0.93
    /// Share of the energy at the fundamental itself: -25 dB.
    private static let fundamental = 0.003

    static func measure(_ samples: [Float], rate: Double) -> Self? {
        guard rate == 44100 || rate == 48000, samples.count <= Int(rate * 10),
              samples.allSatisfy({ $0.isFinite && abs($0) < 1 }),
              let start = samples.firstIndex(where: { abs($0) > 0.005 }),
              let end = samples.lastIndex(where: { abs($0) > 0.005 }) else { return nil }
        let width = Int(rate * 0.08), edge = Int(rate * 0.03)
        let last = end - edge - width + 1
        guard last >= start + edge + width else { return nil }
        var readings = [(hz: Double, clarity: Double)?]()
        for at in Array(stride(from: start + edge, to: last, by: width / 2)) + [last] {
            guard !Task.isCancelled else { return nil }
            readings.append(window(samples[at..<(at + width)].map(Double.init), rate: rate))
        }
        guard let first = readings.firstIndex(where: { $0 != nil }), let final = readings.lastIndex(where: { $0 != nil })
        else { return nil }
        let clear = readings[first...final].compactMap { $0 }
        guard clear.count == final - first + 1, clear.count >= 3, 10 * clear.count >= 7 * readings.count else { return nil }
        let pitches = clear.map(\.hz), minimum = clear.map(\.clarity).min() ?? 0
        guard let low = pitches.min(), let high = pitches.max(), 1200 * log2(high / low) <= 10 else { return nil }
        return Self(hz: pitches.reduce(0, +) / Double(pitches.count), minimumFit: minimum, windows: pitches.count)
    }

    /// The pitch of one window; nil when it is quiet, clipped, without a clear period or without a fundamental.
    static func window(_ raw: [Double], rate: Double) -> (hz: Double, clarity: Double)? {
        let width = raw.count, peak = raw.map(abs).max() ?? 0
        guard raw.reduce(0, { $0 + $1 * $1 }) / Double(width) >= 0.0001,
              Double(raw.filter { abs($0) >= 0.999 * peak }.count) <= 0.06 * Double(width) else { return nil }
        let mean = raw.reduce(0, +) / Double(width)
        let centred = raw.map { $0 - mean }
        guard let found = period(centred, rate: rate), (80...1000).contains(found.hz),
              share(of: found.hz, in: centred, rate: rate) >= fundamental else { return nil }
        return found
    }

    /// Part of the power that lies at `hz`, under a Hann window so that neighbours do not leak in.
    private static func share(of hz: Double, in x: [Double], rate: Double) -> Double {
        var real = 0.0, imaginary = 0.0, power = 0.0, weight = 0.0
        for (i, v) in x.enumerated() {
            let w = 0.5 - 0.5 * cos(2 * .pi * Double(i) / Double(x.count - 1))
            let phase = 2 * .pi * hz * Double(i) / rate
            real += w * v * cos(phase); imaginary += w * v * sin(phase)
            power += w * v * v; weight += w
        }
        return power > 0 ? 2 * (real * real + imaginary * imaginary) / (weight * power) : 0
    }

    /// 2*sum(x[i]x[i+lag]) / (sum x[i]^2 + sum x[i+lag]^2) over the overlap.
    private static func nsdf(_ x: [Double], lag: Int) -> Double {
        let n = x.count - lag
        guard n > 0 else { return 0 }
        // Six hundred lags for every 5 ms of a note, and every note of the bounce is read: the sums are vectors.
        var dot = 0.0, first = 0.0, second = 0.0
        x.withUnsafeBufferPointer { p in
            guard let base = p.baseAddress else { return }
            vDSP_dotprD(base, 1, base + lag, 1, &dot, vDSP_Length(n))
            vDSP_svesqD(base, 1, &first, vDSP_Length(n))
            vDSP_svesqD(base + lag, 1, &second, vDSP_Length(n))
        }
        return first + second > 0 ? 2 * dot / (first + second) : 0
    }

    private static func period(_ x: [Double], rate: Double) -> (hz: Double, clarity: Double)? {
        let hi = Int(rate / 80) + 1, lo = 4
        guard x.count > 2 * hi else { return nil }
        let score = (0...hi).map { nsdf(x, lag: $0) }
        // Key maxima: the highest point of each positive lobe after the first zero crossing.
        var t = 1, peaks = [Int]()
        while t < hi && score[t] > 0 { t += 1 }
        while t < hi {
            while t < hi && score[t] <= 0 { t += 1 }
            var best: Int?
            while t < hi && score[t] > 0 {
                if best == nil || score[t] > score[best!] { best = t }
                t += 1
            }
            if let b = best, b >= lo, score[b] >= score[b - 1], score[b] >= score[b + 1] { peaks.append(b) }
        }
        // The shortest lag within 7% of the best peak: multiples of the period score
        // the same, so this never lands on a sub-octave. Periods shorter than the
        // search (above 1 kHz) are found first and refused by the caller's range.
        guard let top = peaks.map({ score[$0] }).max(), top >= clarity,
              let p = peaks.first(where: { score[$0] >= 0.93 * top }) else { return nil }
        let a = score[p - 1], b = score[p], c = score[p + 1]
        let curve = a - 2 * b + c
        let lag = Double(p) + (curve == 0 ? 0 : 0.5 * (a - c) / curve)
        // Whole periods further out must stay as clear; a near-periodic pair of voices drifts.
        for m in stride(from: 2, through: Int(Double(x.count) / 2 / lag), by: 1) {
            let at = Int((Double(m) * lag).rounded())
            guard (-1...1).contains(where: { nsdf(x, lag: at + $0) >= 0.9 }) else { return nil }
        }
        return (rate / lag, b)
    }

    // Reuse the path policy and require the exact content already measured by
    // compare_spectra. Decode only bounded PCM from the held descriptor.
    static func read(_ url: URL, matching fingerprint: String) -> Self? {
        // Match AudioFeatureExtractionEngine.comparisonOpenPath. Foundation
        // spells /private/var as /var, which O_NOFOLLOW_ANY correctly rejects.
        // A substituted parent must still resolve to the validated logical path.
        guard let physical = realpath(url.path, nil) else { return nil }
        defer { free(physical) }
        guard URL(fileURLWithPath: String(cString: physical)).standardizedFileURL.path == url.path else { return nil }
        let fd = open(physical, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              (1...8_000_000).contains(info.st_size) else { return nil }
        func matches() -> Bool {
            var bytes = [UInt8](repeating: 0, count: Int(info.st_size))
            let n = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, 0) }
            return n == bytes.count && "sha256:" + OfflineOrganize.sha256(bytes) == fingerprint
        }
        guard matches(), let file = try? AVAudioFile(forReading: URL(fileURLWithPath: "/dev/fd/\(fd)")),
              file.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM else { return nil }
        let frames = Int(file.length)
        guard (1...480000).contains(frames), (1...2).contains(file.processingFormat.channelCount),
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 32768) else { return nil }
        // AVAudioFile may return whole packets first and a short tail on
        // the next read. Require progress through the entire declared span.
        var samples = [Float]()
        samples.reserveCapacity(frames)
        while samples.count < frames {
            guard !Task.isCancelled else { return nil }
            let requested = min(buffer.frameCapacity, AVAudioFrameCount(frames - samples.count))
            do { try file.read(into: buffer, frameCount: requested) } catch { return nil }
            guard buffer.frameLength > 0, buffer.frameLength <= requested,
                  let data = buffer.floatChannelData else { return nil }
            let chunk = UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength))
            if file.processingFormat.channelCount == 2 {
                guard chunk.indices.allSatisfy({ abs(chunk[$0] - data[1][$0]) < 0.0001 }) else { return nil }
            }
            samples.append(contentsOf: chunk)
        }
        guard matches() else { return nil }
        return measure(samples, rate: file.processingFormat.sampleRate)
    }
}

extension FlexPitchTone {
    // A verified bounce may have no measurable F0. A missing receipt
    // cannot establish which render we are looking at.
    struct Render: Sendable {
        let hz: Double?
        /// Why there is no verified bounce, in the words of the bounce itself.
        var unbound: String?
        var audio: FlexNoteSound.Audio?

        static func refusal(_ message: String) -> String {
            let body = (try? JSONSerialization.jsonObject(with: Data(message.utf8))) as? [String: Any]
            return body?["hint"] as? String ?? body?["error"] as? String ?? String(message.prefix(300))
        }
    }

    static func renderOffset(start: Int, origin: String?, barTicks: Int, bpm: Double) -> Int? {
        // Logic can start a project bounce at the selected region instead of bar one.
        guard let fields = origin?.split(whereSeparator: { $0.isWhitespace }), fields.count == 4,
              let bar = Int(fields[0]), bar > 0, fields.dropFirst().allSatisfy({ $0 == "1" }),
              barTicks > 0, bpm.isFinite, bpm > 0 else { return nil }
        let frames = Double(bar - 1) * Double(barTicks) * 48000 / (bpm * 960 / 60)
        guard let offset = Int(exactly: frames.rounded()), offset <= start else { return nil }
        return start - offset
    }

    static func rendered(_ path: String, start: Int, count: Int, router: ChannelRouter) async -> Render? {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let output = directory.appendingPathComponent("tone.wav")
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: false)
            let result = await ProjectBounce.run(params: [
                "output_dir": .string(directory.path), "filename": .string("tone"), "file_type": .string("wav"),
                "bit_depth": .string("24"), "sample_rate": .int(48000),
                "timeout_seconds": .int(50)
                // The saved selection is the note's region, and no more than 60 s are read.
            ], project: path, range: .selection) { params in
                await router.route(operation: "project.bounce", params: params)
            }
            var reading: Double?
            var audio: FlexNoteSound.Audio?
            var bound = false
            var origin: String?
            if result.isSuccess,
               let receipt = (try? JSONSerialization.jsonObject(with: Data(result.message.utf8))) as? [String: Any],
               receipt["state"] as? String == "A", receipt["verified"] as? Bool == true,
               receipt["bounce_fired"] as? Bool == true {
                bound = true
                origin = (receipt["settings"] as? [String: Any])?["start"] as? String
            }
            if bound, let data = try? OfflineProjectEditor.load(URL(fileURLWithPath: path)),
               let tempo = data.tempo(), tempo.eventCount == 1,
               case let signatures = data.timeSignatures(), signatures.count == 1,
               let offset = renderOffset(start: start, origin: origin, barTicks: signatures[0].barTicks, bpm: tempo.bpm),
               let file = try? AVAudioFile(forReading: output),
               file.processingFormat.sampleRate == 48000, file.processingFormat.channelCount == 2,
               file.length >= offset + count,
               let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 32768) {
                // Zero count requests the whole bounded project for comparison
                // outside the note. Keep both channels and the observed origin.
                let whole = count == 0
                let requested = whole ? Int(file.length) : count
                if !whole { file.framePosition = Int64(offset) }
                var right = [Float]()
                var samples = [Float]()
                while requested <= 2_880_000 && samples.count < requested && !Task.isCancelled {
                    let want = min(buffer.frameCapacity, UInt32(requested - samples.count))
                    guard (try? file.read(into: buffer, frameCount: want)) != nil,
                          buffer.frameLength > 0, let channels = buffer.floatChannelData else { break }
                    let part = UnsafeBufferPointer(start: channels[0], count: Int(buffer.frameLength))
                    if whole {
                        right.append(contentsOf: UnsafeBufferPointer(start: channels[1], count: part.count))
                    } else if !part.indices.allSatisfy({ abs(part[$0] - channels[1][$0]) < 0.0001 }) { break }
                    samples.append(contentsOf: part)
                }
                if whole, samples.count == requested {
                    audio = .init(left: samples, right: right, region: offset)
                } else if samples.count == requested {
                    reading = measure(samples, rate: 48000)?.hz
                }
            }
            // An export that was sent and not collected keeps its record here; the next bounce call reads it.
            guard bound else { return Render(hz: nil, unbound: Render.refusal(result.message)) }
            if fm.fileExists(atPath: output.path) { try fm.removeItem(at: output) }
            guard rmdir(directory.path) == 0 else { return nil }
            return Render(hz: reading, audio: audio)
        } catch { return nil }
    }
}
