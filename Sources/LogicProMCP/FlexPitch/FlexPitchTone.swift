import AVFoundation
import Foundation

/// Single sustained test tone. The fit rejects extra spectral energy even when
/// two voices share a period. This does not classify arbitrary vocals as mono.
struct FlexPitchTone: Encodable {
    let hz: Double
    let minimumFit: Double
    let windows: Int

    static func measure(_ samples: [Float], rate: Double) -> Self? {
        guard rate == 44100 || rate == 48000, samples.count <= Int(rate * 10),
              samples.allSatisfy({ $0.isFinite && abs($0) < 1 }),
              let start = samples.firstIndex(where: { abs($0) > 0.005 }),
              let end = samples.lastIndex(where: { abs($0) > 0.005 }) else { return nil }
        let width = Int(rate * 0.08), edge = Int(rate * 0.03)
        let last = end - edge - width + 1
        guard last >= start + edge + width else { return nil }
        var pitches = [Double](), minimum = 1.0
        let weights = (1...6).map { pow(Double($0), -1.3) }
        for at in Array(stride(from: start + edge, to: last, by: width / 2)) + [last] {
            guard !Task.isCancelled else { return nil }
            let x = Array(samples[at..<(at + width)])
            // Positive-going crossings give a frequency independent of the expected pitch.
            var crossings = [Double]()
            for i in 1..<width where x[i - 1] <= 0 && x[i] > 0 {
                crossings.append(Double(i) - Double(x[i]) / Double(x[i] - x[i - 1]))
            }
            guard let first = crossings.first, let final = crossings.last, crossings.count >= 8 else { return nil }
            let hz = rate * Double(crossings.count - 1) / (final - first)
            guard (120...1000).contains(hz) else { return nil }
            var energy = 0.0, dot = 0.0, basis = 0.0, voicedDot = 0.0, voicedBasis = 0.0
            for (i, v) in x.enumerated() {
                let phase = 2 * Double.pi * hz * (Double(i) - first) / rate
                let y = sin(phase)
                // The train-e Flex fixture uses six in-phase harmonics at 1/h^1.3.
                // Require the entire waveform to fit either calibration signal.
                var voiced = y
                for h in 2...6 { voiced += weights[h - 1] * sin(Double(h) * phase) }
                voicedDot += Double(v) * voiced
                voicedBasis += voiced * voiced
                energy += Double(v) * Double(v)
                dot += Double(v) * y
                basis += y * y
            }
            let fit = max(dot * dot / (energy * basis), voicedDot * voicedDot / (energy * voicedBasis))
            guard energy / Double(width) >= 0.0001, fit >= 0.99 else { return nil }
            minimum = min(minimum, fit)
            pitches.append(hz)
        }
        guard let low = pitches.min(), let high = pitches.max(), 1200 * log2(high / low) <= 10 else { return nil }
        return Self(hz: pitches.reduce(0, +) / Double(pitches.count), minimumFit: minimum, windows: pitches.count)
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
        let output = directory.appendingPathComponent("Flex.wav")
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: false)
            let result = await ProjectBounce.run(params: [
                "output_dir": .string(directory.path), "filename": .string("Flex"), "file_type": .string("wav"),
                "bit_depth": .string("24"), "sample_rate": .int(48000), "range": .string("project"),
                "timeout_seconds": .int(50)
            ], project: path) { params in
                await router.route(operation: "project.bounce", params: params)
            }
            var reading: Double?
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
                file.framePosition = Int64(offset)
                var samples = [Float]()
                while samples.count < count && !Task.isCancelled {
                    let want = min(buffer.frameCapacity, UInt32(count - samples.count))
                    guard (try? file.read(into: buffer, frameCount: want)) != nil,
                          buffer.frameLength > 0, let channels = buffer.floatChannelData else { break }
                    let part = UnsafeBufferPointer(start: channels[0], count: Int(buffer.frameLength))
                    guard part.indices.allSatisfy({ abs(part[$0] - channels[1][$0]) < 0.0001 }) else { break }
                    samples.append(contentsOf: part)
                }
                if samples.count == count { reading = measure(samples, rate: 48000)?.hz }
            }
            if fm.fileExists(atPath: output.path) { try fm.removeItem(at: output) }
            guard rmdir(directory.path) == 0 else { return nil }
            return bound ? Render(hz: reading) : nil
        } catch { return nil }
    }
}
