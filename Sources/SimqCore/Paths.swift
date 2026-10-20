import Foundation

/// Everything simq keeps on disk lives under one root (`SIMQ_HOME`, default `~/Library/Application Support/simq`).
public struct SimqPaths: Sendable {
    public let root: URL

    public init(root: URL) { self.root = root }

    public static func fromEnvironment() -> SimqPaths {
        if let env = ProcessInfo.processInfo.environment["SIMQ_HOME"], !env.isEmpty {
            return SimqPaths(root: URL(fileURLWithPath: (env as NSString).expandingTildeInPath))
        }
        let support = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/simq")
        return SimqPaths(root: support)
    }

    public var queue: URL { root.appendingPathComponent("queue") }
    public var incoming: URL { queue.appendingPathComponent("incoming") }
    public var running: URL { queue.appendingPathComponent("running") }
    public var done: URL { queue.appendingPathComponent("done") }
    public var artifacts: URL { root.appendingPathComponent("artifacts") }
    public var derived: URL { root.appendingPathComponent("derived") }
    public var workers: URL { root.appendingPathComponent("workers") }
    public var logs: URL { root.appendingPathComponent("logs") }
    public var bin: URL { root.appendingPathComponent("bin") }
    public var config: URL { root.appendingPathComponent("config.json") }
    /// Unix sockets are limited to 104 bytes of path; `SIMQ_SOCKET` overrides when the root is deep.
    public var socket: URL {
        if let env = ProcessInfo.processInfo.environment["SIMQ_SOCKET"], !env.isEmpty {
            return URL(fileURLWithPath: env)
        }
        return root.appendingPathComponent("broker.sock")
    }
    public var globalBuildLock: URL { derived.appendingPathComponent("global-build.lock") }

    public func artifacts(for id: String) -> URL { artifacts.appendingPathComponent(id) }
    public func worker(_ index: Int) -> URL { workers.appendingPathComponent("\(index)") }

    public func ensureDirectories() throws {
        for dir in [incoming, running, done, artifacts, derived, workers, logs, bin] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }
}
