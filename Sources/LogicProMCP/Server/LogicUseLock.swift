import Darwin
import Foundation

/// Keep the descriptor open throughout the session. An unlocked descriptor
/// distinguishes an idle server from a version predating this protocol.
final class LogicUseLock: Sendable {
    static let path = FileManager.default.temporaryDirectory
        .appendingPathComponent("logic-pro-mcp-logic-in-use.lock").path
    private let fd: Int32

    init(path: String = LogicUseLock.path) {
        fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        if fd < 0 {
            Log.warn("Cannot open Logic use lock (errno \(errno)), continuing", subsystem: "server")
        }
    }

    deinit { if fd >= 0 { close(fd) } }

    /// A second reference to the same open file description distinguishes
    /// active descendants (exempt from flock) and systems where lsof omits
    /// advisory locks. It takes no additional lock.
    func activeReference() -> FileHandle? {
        guard fd >= 0 else { return nil }
        let copy = fcntl(fd, F_DUPFD_CLOEXEC, 0)
        guard copy >= 0 else {
            Log.warn("Cannot mark active Logic use (errno \(errno))", subsystem: "server")
            return nil
        }
        return FileHandle(fileDescriptor: copy, closeOnDealloc: true)
    }

    /// Called under StartupReadiness's mutex. Only actual contention blocks use.
    func canStart() -> Bool {
        guard fd >= 0, flock(fd, LOCK_SH | LOCK_NB) != 0 else { return true }
        let error = errno
        guard error == EWOULDBLOCK else {
            Log.warn("Cannot share Logic use lock (errno \(error)), continuing", subsystem: "server")
            return true
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        let count = pread(fd, &bytes, bytes.count, 0)
        guard count > 0, count < bytes.count,
              let owner = pid_t(String(decoding: bytes.prefix(count), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)), owner > 1 else { return false }
        var pid = getppid()
        var seen = Set<pid_t>()
        while pid > 1, seen.insert(pid).inserted {
            if pid == owner { return true }
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { break }
            pid = pid_t(info.pbi_ppid)
        }
        return false
    }
}
