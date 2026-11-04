import CryptoKit
import Darwin
import Foundation

public enum Log {
    private static let lock = NSLock()
    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    public static var prefix = "simq"

    public static func info(_ message: String) { write("info", message) }
    public static func error(_ message: String) { write("error", message) }

    private static func write(_ level: String, _ message: String) {
        lock.lock(); defer { lock.unlock() }
        let line = "\(formatter.string(from: Date())) \(prefix) \(level): \(message)\n"
        FileHandle.standardError.write(line.data(using: .utf8)!)
    }
}

public func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

public func sha256(_ string: String) -> String { sha256(Data(string.utf8)) }

/// An advisory `flock` on a file: exclusive for building DerivedData, shared while tests read it.
public final class FileLock {
    public let url: URL
    private var fd: Int32 = -1

    public init(_ url: URL) {
        self.url = url
    }

    /// Blocks until the lock is held. `shared` lets several holders in at once.
    public func lock(shared: Bool = false) throws {
        if fd < 0 {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
            guard fd >= 0 else { throw SocketError.sys("open \(url.path)", errno) }
        }
        while flock(fd, shared ? LOCK_SH : LOCK_EX) != 0 {
            if errno != EINTR { throw SocketError.sys("flock \(url.path)", errno) }
        }
    }

    public func tryLock(shared: Bool = false) throws -> Bool {
        if fd < 0 {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
            guard fd >= 0 else { throw SocketError.sys("open \(url.path)", errno) }
        }
        return flock(fd, (shared ? LOCK_SH : LOCK_EX) | LOCK_NB) == 0
    }

    public func unlock() {
        if fd >= 0 { flock(fd, LOCK_UN); close(fd); fd = -1 }
    }

    deinit { unlock() }
}

/// The outcome of running a command.
public struct CommandResult: Sendable {
    public var status: Int32
    public var timedOut: Bool
    public var cancelled: Bool
    public var duration: TimeInterval
    public var output: String
    /// Killed because it printed nothing for `idleTimeout` seconds (`timedOut` is set too).
    public var idleTimedOut: Bool = false
}

/// Runs commands in their own process group, so a timeout or cancel kills xcodebuild and everything it spawned.
/// Output goes to a log file (and is optionally captured). The running group id is written to `pidFile`, so a
/// worker restarted after a crash can kill what its previous self left behind.
public final class CommandRunner: @unchecked Sendable {
    private let lock = NSLock()
    private var currentPgid: pid_t = 0
    private var cancelFlag = false
    private var lastOutput: Date?
    public var pidFile: URL?

    /// When the running command last printed something (or started); nil when nothing runs. Heartbeats carry it,
    /// so the broker can tell a hung command from a busy one.
    public var lastOutputAt: Date? {
        lock.lock(); defer { lock.unlock() }
        return lastOutput
    }

    public init(pidFile: URL? = nil) { self.pidFile = pidFile }

    public func cancel() {
        lock.lock()
        cancelFlag = true
        let pgid = currentPgid
        lock.unlock()
        if pgid > 0 { killGroup(pgid) }
    }

    public func resetCancel() {
        lock.lock(); cancelFlag = false; lock.unlock()
    }

    public var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelFlag
    }

    private func killGroup(_ pgid: pid_t) {
        kill(-pgid, SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { kill(-pgid, SIGKILL) }
    }

    /// Kills a process group left by a previous run of this worker (from `pidFile`).
    public static func killLeftover(pidFile: URL) {
        guard let text = try? String(contentsOf: pidFile, encoding: .utf8), let pgid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pgid > 1 else { return }
        if kill(-pgid, 0) == 0 {
            Log.info("killing leftover process group \(pgid) from a previous run")
            kill(-pgid, SIGKILL)
        }
        try? FileManager.default.removeItem(at: pidFile)
    }

    @discardableResult
    public func run(_ executable: String, _ args: [String], cwd: String? = nil, env: [String: String]? = nil,
                    log: URL? = nil, capture: Bool = false, timeout: TimeInterval? = nil,
                    idleTimeout: TimeInterval? = nil) -> CommandResult {
        let start = Date()
        var logHandle: FileHandle?
        if let log {
            try? FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: log.path) { FileManager.default.createFile(atPath: log.path, contents: nil) }
            logHandle = try? FileHandle(forWritingTo: log)
            logHandle?.seekToEndOfFile()
            logHandle?.write("$ \(([executable] + args).joined(separator: " "))\n".data(using: .utf8)!)
        }
        defer { try? logHandle?.close() }

        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else {
            return CommandResult(status: 127, timedOut: false, cancelled: false, duration: 0, output: "pipe failed")
        }
        let (readFd, writeFd) = (fds[0], fds[1])

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, writeFd, 1)
        posix_spawn_file_actions_adddup2(&actions, writeFd, 2)
        posix_spawn_file_actions_addclose(&actions, readFd)
        posix_spawn_file_actions_addclose(&actions, writeFd)
        if let cwd { posix_spawn_file_actions_addchdir_np(&actions, cwd) }

        var attrs: posix_spawnattr_t?
        posix_spawnattr_init(&attrs)
        defer { posix_spawnattr_destroy(&attrs) }
        // Its own process group (pgid = pid), so killing -pid takes children (simctl, xctest runners) with it.
        posix_spawnattr_setpgroup(&attrs, 0)
        var defaultSignals = sigset_t()
        sigfillset(&defaultSignals)
        posix_spawnattr_setsigdefault(&attrs, &defaultSignals)
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        posix_spawnattr_setsigmask(&attrs, &noSignals)
        posix_spawnattr_setflags(&attrs, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT))

        var environment = ProcessInfo.processInfo.environment
        // simq only reads the repositories it is pointed at: no opportunistic index refreshes by git.
        if executable.hasSuffix("/git") { environment["GIT_OPTIONAL_LOCKS"] = "0" }
        if let env { environment.merge(env) { $1 } }
        let argv: [UnsafeMutablePointer<CChar>?] = ([executable] + args).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { argv.forEach { free($0) }; envp.forEach { free($0) } }

        lock.lock()
        if cancelFlag {
            lock.unlock()
            close(readFd); close(writeFd)
            return CommandResult(status: -1, timedOut: false, cancelled: true, duration: 0, output: "")
        }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, executable, &actions, &attrs, argv, envp)
        close(writeFd)
        guard rc == 0 else {
            lock.unlock()
            close(readFd)
            let msg = "could not start \(executable): \(String(cString: strerror(rc)))"
            logHandle?.write("\(msg)\n".data(using: .utf8)!)
            return CommandResult(status: 127, timedOut: false, cancelled: false, duration: 0, output: msg)
        }
        currentPgid = pid
        lastOutput = Date()
        if let pidFile { try? "\(pid)\n".write(to: pidFile, atomically: true, encoding: .utf8) }
        lock.unlock()

        var captured = Data()
        let readDone = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            var buf = [UInt8](repeating: 0, count: 65536)
            while true {
                let n = read(readFd, &buf, buf.count)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { break }
                let chunk = Data(buf[0..<n])
                self.lock.lock(); self.lastOutput = Date(); self.lock.unlock()
                logHandle?.write(chunk)
                if capture { captured.append(chunk) }
            }
            readDone.signal()
        }

        var status: Int32 = 0
        var timedOut = false
        var idleTimedOut = false
        let deadline = timeout.map { Date().addingTimeInterval($0) }
        let idleLimit = idleTimeout.flatMap { $0 > 0 ? $0 : nil }
        let polling = deadline != nil || idleLimit != nil
        while true {
            let w = waitpid(pid, &status, polling ? WNOHANG : 0)
            if w == pid { break }
            if w < 0 && errno != EINTR { break }
            if !timedOut, let deadline, Date() >= deadline {
                timedOut = true
                logHandle?.write("\nsimq: timed out after \(Int(timeout!))s, killing process group \(pid)\n".data(using: .utf8)!)
                killGroup(pid)
            } else if !timedOut, let idleLimit, let last = lastOutputAt, Date().timeIntervalSince(last) >= idleLimit {
                // Wedged, not slow: xcodebuild that stopped printing rarely starts again.
                timedOut = true
                idleTimedOut = true
                logHandle?.write("\nsimq: no output for \(Int(idleLimit))s, killing process group \(pid)\n".data(using: .utf8)!)
                killGroup(pid)
            }
            if polling { usleep(100_000) }
        }
        // Grandchildren may keep the pipe open; do not wait on them forever.
        if readDone.wait(timeout: .now() + 10) == .timedOut { kill(-pid, SIGKILL); _ = readDone.wait(timeout: .now() + 2) }
        close(readFd)

        lock.lock()
        currentPgid = 0
        lastOutput = nil
        let cancelled = cancelFlag
        lock.unlock()
        if let pidFile { try? FileManager.default.removeItem(at: pidFile) }
        let exit: Int32 = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
        return CommandResult(status: exit, timedOut: timedOut, cancelled: cancelled,
                             duration: Date().timeIntervalSince(start), output: String(decoding: captured, as: UTF8.self),
                             idleTimedOut: idleTimedOut)
    }
}

/// Runs a short command and returns trimmed stdout+stderr (status in the tuple).
@discardableResult
public func shell(_ executable: String, _ args: [String], cwd: String? = nil, timeout: TimeInterval = 120) -> (status: Int32, output: String) {
    let r = CommandRunner().run(executable, args, cwd: cwd, capture: true, timeout: timeout)
    return (r.status, r.output.trimmingCharacters(in: .whitespacesAndNewlines))
}

public func formatDuration(_ seconds: Double?) -> String {
    guard let s = seconds else { return "-" }
    if s < 60 { return String(format: "%.0fs", s) }
    let m = Int(s) / 60, r = Int(s) % 60
    return "\(m)m\(String(format: "%02d", r))s"
}
