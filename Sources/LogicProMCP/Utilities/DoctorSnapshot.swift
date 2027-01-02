import Darwin
import Foundation

struct DoctorClient: Codable, Equatable, Sendable {
    let name: String
    let version: String

    init(name: String?, version: String? = nil) {
        switch name?.lowercased() {
        case "codex", "codex-mcp-client", "codex_cli_rs", "com.openai.codex": self.name = "Codex"
        case "claude", "claude desktop", "claude-desktop", "com.anthropic.claudefordesktop": self.name = "Claude Desktop"
        case "claude-code", "claude_code", "claude code": self.name = "Claude Code"
        case "cursor", "com.todesktop.230313mzl4w4u92": self.name = "Cursor"
        case "vscode", "vs code", "visual studio code", "com.microsoft.vscode": self.name = "VS Code"
        case "windsurf", "com.exafunction.windsurf": self.name = "Windsurf"
        case "zed", "dev.zed.zed": self.name = "Zed"
        case "com.apple.terminal", "terminal": self.name = "Terminal"
        case "com.googlecode.iterm2", "iterm2": self.name = "iTerm"
        case "logicpromcp": self.name = "LogicProMCP"
        default: self.name = "unknown"
        }
        self.version = Self.number(version)
    }

    static func number(_ value: String?) -> String {
        guard let value, value.range(of: #"^[0-9]{1,9}(\.[0-9]{1,9}){1,4}\z"#, options: .regularExpression) != nil
        else { return "unknown" }
        return value
    }

    // One stdio connection per server process. Never retain the raw initialize frame.
    final class Session: @unchecked Sendable {
        private let lock = NSLock()
        private var first: DoctorClient?
        var value: DoctorClient { lock.withLock { first ?? DoctorClient(name: nil) } }
        func record(_ client: DoctorClient) { lock.withLock { if first == nil { first = client } } }
    }
    static let session = Session()
}

// The lifetime group lease used to contain zero bytes. Only its holder writes,
// at acquisition, never while diagnosing. Reject stale records even after PID reuse.
struct DoctorOwner: Codable {
    static let filename = "logic-pro-mcp-virtual-midi-group-ownership.lock"
    let pid: pid_t
    let start: UInt64
    let version: String

    static func info(_ pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? info : nil
    }

    /// The path a process was started by. `proc_pidpath` answers ENOENT once the file is deleted, which is what an
    /// upgrade that removes the old version leaves behind; the kernel keeps this one.
    static func launchPath(_ pid: pid_t) -> String? {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        let path = bytes[MemoryLayout<Int32>.size..<size].prefix { $0 != 0 }
        return path.isEmpty ? nil : String(decoding: path, as: UTF8.self)
    }

    static func startTime(_ pid: pid_t) -> UInt64? {
        info(pid).map { $0.pbi_start_tvsec * 1_000_000 + $0.pbi_start_tvusec }
    }

    static func record(_ fd: Int32) {
        var file = stat()
        guard fstat(fd, &file) == 0, file.st_uid == geteuid(), file.st_nlink == 1,
              file.st_mode & S_IFMT == S_IFREG, let start = startTime(getpid()),
              let data = try? JSONEncoder().encode(Self(pid: getpid(), start: start, version: ServerConfig.serverVersion)),
              ftruncate(fd, 0) == 0 else { return }
        _ = data.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, 0) }
    }

    static func read() -> Self? {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(filename).path
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var bytes = [UInt8](repeating: 0, count: 256)
        let count = Darwin.read(fd, &bytes, bytes.count)
        guard count > 0, let owner = try? JSONDecoder().decode(Self.self, from: Data(bytes.prefix(count))),
              owner.pid > 0, startTime(owner.pid) == owner.start else { return nil }
        return owner
    }
}

struct DoctorSnapshot: Codable, Equatable, Sendable {
    struct Copy: Codable, Equatable, Sendable {
        let current: Bool
        let version: String
        var installed: String
        let missing: Bool
        let starter: String
        let principal: String
        let midiOwner: Bool

        var replaced = false
        var cellar = false

        static func changedAfterStart(startMicros: UInt64?, changeMicros: UInt64?) -> Bool {
            guard let startMicros, let changeMicros else { return false }
            return changeMicros > startMicros
        }

        var older: Bool {
            if version != "unknown", installed != "unknown", SetupDoctor.compareVersions(version, installed) < 0 { return true }
            let comparable = version == "unknown" && cellar ? installed : version
            return !current && comparable != "unknown" && SetupDoctor.compareVersions(comparable, ServerConfig.serverVersion) < 0
        }

        var idle = false
        var stale: Bool { !idle && (missing || replaced || older) }
    }

    var client: DoctorClient?
    var principal = "unknown"
    var starter = "unknown"
    var copies: [Copy] = []
    var os = "unknown"
    var build = "unknown"
    var logic = "unknown"
    var logicBuild = "unknown"
    var variant = "unknown"
    var permissions: [String: String] = [:]
    var screen = ""
    var cause = "unknown"
    var observations: [String: String] = [:]
    var readable: [String] = []
    var notes: [String] = []

    static func host(_ pid: pid_t) -> String {
        guard let path = TCCResponsibility.executablePath(of: pid) else { return "unknown" }
        return DoctorClient(name: TCCResponsibility.bundleIdentifier(forExecutablePath: path)
                            ?? (path as NSString).lastPathComponent).name
    }

    static func launcher(_ pid: pid_t) -> String {
        var cursor = pid
        for _ in 0..<10 {
            guard let info = DoctorOwner.info(cursor), info.pbi_ppid > 1 else { break }
            cursor = pid_t(info.pbi_ppid)
            let label = host(cursor)
            if label != "unknown" { return label }
        }
        return "unknown"
    }

    /// Every running server and its file, also one whose file was deleted (`deleted`).
    static func servers() -> [pid_t: (path: String, deleted: Bool)] {
        var pids = [pid_t](repeating: 0, count: Int(max(0, proc_listallpids(nil, 0))) + 64)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        var result: [pid_t: (path: String, deleted: Bool)] = [:]
        for pid in pids.prefix(Int(max(0, count))) where pid > 0 {
            if let path = TCCResponsibility.executablePath(of: pid) {
                if path.hasSuffix("/LogicProMCP") { result[pid] = (path, false) }
            } else if let path = DoctorOwner.launchPath(pid),
                      (path as NSString).lastPathComponent == "LogicProMCP" {
                result[pid] = (path, true)
            }
        }
        return result
    }

    // Same proof as exclusive.py: one unlocked numeric descriptor. A second
    // reference marks active descendants even on hosts that omit lock flags.
    static func idleServers(_ pids: Set<pid_t>, path: String, output: String) -> Set<pid_t> {
        guard output.hasSuffix("\0\n") else { return [] }
        var pid: pid_t?
        var idle = Set<pid_t>(), active = Set<pid_t>()
        for record in output.components(separatedBy: "\0\n") {
            let fields = record.split(separator: "\0")
            if let process = fields.first(where: { $0.first == "p" }) {
                pid = pid_t(process.dropFirst())
                continue
            }
            guard let pid, pids.contains(pid), fields.contains(where: { $0 == "n" + path }),
                  fields.contains(where: { $0.first == "f" && UInt32($0.dropFirst()) != nil }) else { continue }
            if !idle.insert(pid).inserted || fields.contains(where: {
                $0.first == "l" && !$0.dropFirst().trimmingCharacters(in: .whitespaces).isEmpty
            }) { active.insert(pid) }
        }
        return idle.subtracting(active)
    }

    static func idleServers(_ pids: Set<pid_t>, path: String = LogicUseLock.path) -> Set<pid_t> {
        // The temporary folder is reached through /var, and lsof prints the file's own path, /private/var.
        guard !pids.isEmpty, let resolved = realpath(path, nil) else { return [] }
        defer { free(resolved) }
        guard case .completed(let out) = BoundedProcessRunner.run(
            executable: "/usr/sbin/lsof", arguments: ["-nP", "-F0pfln", "-p", pids.map { String($0) }.joined(separator: ",")],
            timeout: 1), out.exitCode == 0, out.stderr.isEmpty, !out.stdoutTruncated, !out.stderrTruncated else { return [] }
        return idleServers(pids, path: String(cString: resolved), output: out.stdout)
    }

    // #2051. Join only the latest PostEvent transaction by its exact ID.
    // Never retain raw log text, paths or arbitrary subject identifiers.
    mutating func recordPostEvent(_ log: String) {
        func field(_ name: String, in row: Substring) -> String? {
            guard let range = row.range(of: name + "=") else { return nil }
            return String(row[range.upperBound...].prefix { !$0.isWhitespace && $0 != "," })
        }
        let rows = log.split(separator: "\n")
        guard let request = rows.last(where: { field("service", in: $0) == "kTCCServicePostEvent" }),
              let id = field("msgID", in: request), !id.isEmpty,
              id.allSatisfy({ $0.isNumber || $0 == "." }) else { return }
        let transaction = rows.filter { field("msgID", in: $0) == id }
        guard let subject = transaction.compactMap({ field("subject", in: $0) }).last,
              principal != "unknown", DoctorClient(name: (subject as NSString).lastPathComponent).name == principal,
              let decision = transaction.last(where: { field("authValue", in: $0) != nil }),
              field("authValue", in: decision) == "0", let raw = field("authReason", in: decision),
              let reason = UInt8(raw) else { return }
        observations["PostEvent decision"] = "subject=\(principal), authValue=0, authReason=\(reason)"
        switch reason {
        case 2, 3: observations["PostEvent reason"] = "macOS reports a user permission setting."
        case 4: observations["PostEvent reason"] = "A system process set this permission."
        case 5, 7: observations["PostEvent reason"] = "A macOS policy blocks key presses."
        case 6: observations["PostEvent reason"] = "A device management profile blocks key presses."
        default: observations["PostEvent reason"] = "macOS logged the refusal without a known explanation."
        }
    }

    static func capture(client: DoctorClient?, status: PermissionChecker.PermissionStatus,
                        executable: String?, progress: DoctorReads?, version: (String) -> SetupDoctor.StaticVersionResult) -> Self {
        let owner = DoctorOwner.read()
        var result = Self(client: client, principal: status.principal.map { host($0.pid) } ?? "unknown",
                          starter: launcher(getpid()))
        let os = ProcessInfo.processInfo.operatingSystemVersion
        result.os = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        var bytes = [CChar](repeating: 0, count: 64)
        var size = bytes.count
        if sysctlbyname("kern.osversion", &bytes, &size, nil, 0) == 0 {
            let build = String(decoding: bytes.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if build.range(of: #"^[0-9]{2}[A-Z][0-9]{1,6}[a-z]?$"#, options: .regularExpression) != nil {
                result.build = build
            }
        }
        result.permissions = ["Accessibility": status.accessibilityState.rawValue,
                              "Automation Logic": status.logicNeedsConsent ? "not_asked" : status.automationState.rawValue,
                              "Automation System Events": status.eventsNeedConsent ? "not_asked" : status.systemEventsAutomationState.rawValue,
                              "PostEvent": status.postEventAccessState.rawValue]
        progress?.save(result)
        result.logic = DoctorClient.number(ProcessUtils.logicProVersion())
        if let build = ProcessUtils.logicProBuild(),
           build.range(of: #"^[0-9]{1,9}(\.[0-9]{1,9}){0,4}\z"#, options: .regularExpression) != nil {
            result.logicBuild = build
        }
        result.variant = LogicProTarget.current.variantLabel
        progress?.save(result)
        let servers = servers()
        let peers = Set(servers.keys.filter { $0 != getpid() })
        let idle = idleServers(peers)
        for pid in (client == nil ? [] : [getpid()]) + peers.sorted() {
            guard let (path, deleted) = servers[pid] else { continue }
            let current = pid == getpid()
            let owns = owner?.pid == pid
            let running = current ? ServerConfig.serverVersion : (owns ? owner?.version : nil)
            let responsible = TCCResponsibility.responsiblePID(for: pid).map(host) ?? "unknown"
            let start = DoctorOwner.startTime(pid)
            var file = stat()
            // A deleted file with a new one under its name (a link that an upgrade turned) was replaced.
            let found = stat(path, &file) == 0
            let missing = !found && errno == ENOENT
            let changed = found ? UInt64(max(0, file.st_ctimespec.tv_sec)) * 1_000_000
                + UInt64(file.st_ctimespec.tv_nsec / 1000) : nil
            let target = current ? executable ?? path : path
            guard start == DoctorOwner.startTime(pid) else { continue }
            let copy = Copy(current: current, version: DoctorClient.number(running),
                            installed: "unknown", missing: missing, starter: launcher(pid),
                            principal: responsible, midiOwner: owns,
                            replaced: (deleted && found) || Copy.changedAfterStart(startMicros: start, changeMicros: changed),
                            cellar: path.contains("/Cellar/"), idle: idle.contains(pid))
            result.copies.append(copy)
            progress?.save(result)
            if case let .version(value) = version(target) {
                result.copies[result.copies.count - 1].installed = DoctorClient.number(value)
            }
        }
        progress?.save(result)
        result.observations = DoctorRegistrations.inspect(version: version)
        if status.accessibility && status.postEventAccessState == .notGranted && result.principal != "unknown",
           case .completed(let log) = BoundedProcessRunner.run(
               executable: "/usr/bin/log", arguments: ["show", "--last", "5m", "--style", "compact", "--predicate",
                   #"subsystem == "com.apple.TCC" AND eventMessage CONTAINS "AUTHREQ""#],
               timeout: 1.8, outputLimitBytes: 1_048_576),
           log.exitCode == 0, !log.stdoutTruncated {
            result.recordPostEvent(log.stdout)
        }
        return result
    }
}
