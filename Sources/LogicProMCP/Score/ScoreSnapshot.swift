import CryptoKit
import Darwin
import Foundation

/// Bind hashing and AVAudioFile to the same open file description. Keep the
/// original name too, since the caller must still be able to find that file.
final class ScoreSnapshot {
    typealias Failure = ScoreMeasurement.Failure

    struct Binding {
        let url: URL
        let original: stat

        func verifyPath() throws {
            var named = stat()
            guard stat(url.path, &named) == 0 else { throw Failure.changed }
            try verify(named)
        }

        func verify(_ file: stat) throws {
            guard file.st_dev == original.st_dev, file.st_ino == original.st_ino,
                  file.st_size == original.st_size,
                  file.st_mtimespec.tv_sec == original.st_mtimespec.tv_sec,
                  file.st_mtimespec.tv_nsec == original.st_mtimespec.tv_nsec,
                  file.st_ctimespec.tv_sec == original.st_ctimespec.tv_sec,
                  file.st_ctimespec.tv_nsec == original.st_ctimespec.tv_nsec
            else { throw Failure.changed }
        }
    }

    let binding: Binding
    private let descriptor: Int32

    init(_ url: URL) throws {
        let path = url.path
        guard url.isFileURL, path == path.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.utf8.contains(0) else { throw Failure.invalidPCM }
        let checked = try AudioAnalyzer.validatedURL(path, policy: .default, runtime: .production)
        var physical = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(checked.path, &physical) != nil else { throw Failure.changed }
        let resolved = String(decoding: physical.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        guard URL(fileURLWithPath: resolved).standardizedFileURL.path == checked.path else {
            throw Failure.changed
        }
        let fd = open(resolved, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw Failure.invalidPCM }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0,
              info.st_size <= AudioAnalyzer.defaultMaximumInputFileSizeBytes else {
            close(fd)
            throw Failure.invalidPCM
        }
        descriptor = fd
        binding = Binding(url: url, original: info)
    }

    deinit { close(descriptor) }

    func verify() throws {
        try binding.verifyPath()
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw Failure.changed }
        try binding.verify(info)
    }

    func decode(candidate: Bool) throws -> ScorePCM {
        try verify()
        let pcm = try ScorePCM.open(URL(fileURLWithPath: "/dev/fd/\(descriptor)"), candidate: candidate)
        try verify()
        return pcm
    }

    func hash() throws -> String {
        var digest = SHA256()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        var offset: off_t = 0
        while offset < binding.original.st_size {
            try Task.checkCancellation()
            let wanted = min(buffer.count, Int(binding.original.st_size - offset))
            let n = buffer.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, wanted, offset) }
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw Failure.changed }
            buffer.withUnsafeBytes { digest.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0.prefix(n))) }
            offset += off_t(n)
        }
        try verify()
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
