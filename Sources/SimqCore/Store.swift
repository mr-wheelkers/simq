import Foundation

/// The disk queue: one JSON file per job in `incoming/`, `running/` or `done/`. Every write is
/// write-temp-then-rename, so a crash leaves either the old or the new file, never half of one.
public final class JobStore {
    public let paths: SimqPaths
    private let fm = FileManager.default

    public init(paths: SimqPaths) throws {
        self.paths = paths
        try paths.ensureDirectories()
    }

    private func dir(_ state: JobState) -> URL {
        switch state {
        case .queued: return paths.incoming
        case .running: return paths.running
        case .done: return paths.done
        }
    }

    public func save(_ job: Job) throws {
        let target = dir(job.state).appendingPathComponent("\(job.id).json")
        try atomicWrite(JSON.encoder.encode(job), to: target)
        for other in [JobState.queued, .running, .done] where other != job.state {
            try? fm.removeItem(at: dir(other).appendingPathComponent("\(job.id).json"))
        }
    }

    public func delete(_ id: String) {
        for state in [JobState.queued, .running, .done] {
            try? fm.removeItem(at: dir(state).appendingPathComponent("\(id).json"))
        }
    }

    /// Loads every job. A crash between writing the new file and removing the old one can leave a job in two
    /// directories; the later state wins (done > running > queued) and the stale copy is removed.
    public func loadAll() -> [Job] {
        var byId: [String: Job] = [:]
        let rank: [JobState: Int] = [.queued: 0, .running: 1, .done: 2]
        for state in [JobState.queued, .running, .done] {
            let files = (try? fm.contentsOfDirectory(at: dir(state), includingPropertiesForKeys: nil)) ?? []
            for file in files where file.pathExtension == "json" {
                guard let data = try? Data(contentsOf: file), var job = try? JSON.decoder.decode(Job.self, from: data) else {
                    // Unreadable job files are moved aside, not silently dropped.
                    try? fm.moveItem(at: file, to: file.appendingPathExtension("corrupt"))
                    continue
                }
                job.state = state
                if let existing = byId[job.id], rank[existing.state]! >= rank[state]! {
                    try? fm.removeItem(at: file)
                    continue
                } else if let existing = byId[job.id] {
                    try? fm.removeItem(at: dir(existing.state).appendingPathComponent("\(job.id).json"))
                }
                byId[job.id] = job
            }
        }
        return byId.values.sorted { $0.seq < $1.seq }
    }
}

public func atomicWrite(_ data: Data, to url: URL) throws {
    let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
    try data.write(to: tmp)
    if rename(tmp.path, url.path) != 0 {
        let err = errno
        try? FileManager.default.removeItem(at: tmp)
        throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
    }
}
