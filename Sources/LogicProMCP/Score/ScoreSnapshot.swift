import CryptoKit
import Darwin
import Foundation

/// Pin the exact file bytes once. Descriptor and path checks detect visible
/// edits, but neither an inode nor its timestamps identify the bytes.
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
    private let bytes: NSData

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
        let identity = Binding(url: url, original: info)
        do {
            try identity.verifyPath()
            bytes = try Self.copyBytes(fd, count: Int(info.st_size))
            try identity.verifyPath()
        } catch {
            close(fd)
            throw error
        }
        descriptor = fd
        binding = identity
    }

    deinit { close(descriptor) }

    private static func copyBytes(_ fd: Int32, count: Int) throws -> NSData {
        guard let memory = malloc(count) else { throw Failure.resource }
        let snapshot = NSData(bytesNoCopy: memory, length: count, freeWhenDone: true)
        var offset = 0
        while offset < count {
            try Task.checkCancellation()
            let n = pread(fd, memory.advanced(by: offset), min(count - offset, 1 << 20), off_t(offset))
            if n < 0 && errno == EINTR { continue }
            guard n > 0 else { throw Failure.changed }
            offset += n
        }
        return snapshot
    }

    func verify() throws {
        try binding.verifyPath()
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw Failure.changed }
        try binding.verify(info)
    }

    func decode(candidate: Bool) throws -> ScorePCM {
        try verify()
        let pcm = try ScorePCM.open(bytes, candidate: candidate)
        try verify()
        return pcm
    }

    func hash() throws -> String {
        var digest = SHA256()
        for offset in stride(from: 0, to: bytes.length, by: 1 << 20) {
            try Task.checkCancellation()
            let block = UnsafeRawBufferPointer(start: bytes.bytes.advanced(by: offset),
                                              count: min(bytes.length - offset, 1 << 20))
            digest.update(bufferPointer: block)
        }
        try verify()
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
