import Foundation

/// Disk cleanup shared by `simq prune` and the broker's periodic sweep.
public struct PruneReport: Codable, Sendable, Equatable {
    public var jobs: [String] = []
    public var derived: [String] = []
    public var patches: Int = 0
    public init() {}
}

extension BrokerCore {
    /// Patch files that queued or running jobs still need.
    func patchesInUse() -> Set<String> {
        Set(list(limit: 0).filter { $0.state != .done }.compactMap { $0.request.source.patchPath }.map(canonicalPath))
    }

    /// Removes finished jobs (and their artifacts) older than `resultAge`, DerivedData not built for `derivedAge`
    /// and not locked by a worker, and patches older than `resultAge` that no unfinished job refers to.
    public func sweep(resultAge: TimeInterval, derivedAge: TimeInterval, dryRun: Bool = false, now: Date = Date()) -> PruneReport {
        var report = PruneReport()
        report.jobs = dryRun ? [] : prune(olderThan: resultAge)
        let fm = FileManager.default
        let paths = store.paths

        let derivedCutoff = now.addingTimeInterval(-derivedAge)
        for dir in (try? fm.contentsOfDirectory(at: paths.derived, includingPropertiesForKeys: nil)) ?? [] {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let stamp = dir.appendingPathComponent("simq-stamp.json")
            let date = (try? stamp.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? (try? dir.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? now
            guard date < derivedCutoff else { continue }
            let lock = FileLock(dir.appendingPathComponent("build.lock"))
            guard (try? lock.tryLock()) == true else { continue }  // a worker is building or testing from it
            if !dryRun { try? fm.removeItem(at: dir) }
            lock.unlock()
            report.derived.append(dir.lastPathComponent)
        }

        let inUse = patchesInUse()
        let patchCutoff = now.addingTimeInterval(-resultAge)
        let patchDir = paths.root.appendingPathComponent("patches")
        for f in (try? fm.contentsOfDirectory(at: patchDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            guard !inUse.contains(canonicalPath(f.path)),
                  let d = try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, d < patchCutoff else { continue }
            if !dryRun { try? fm.removeItem(at: f) }
            report.patches += 1
        }
        return report
    }
}

/// One spelling per file: `/var/…` and `/private/var/…` (or a symlinked home) compare equal.
func canonicalPath(_ path: String) -> String {
    URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
}

/// Bytes used under a directory (allocated size, like `du`).
public func diskUsage(_ url: URL) -> Int64 {
    guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey]) else { return 0 }
    var total: Int64 = 0
    for case let f as URL in walker {
        total += Int64((try? f.resourceValues(forKeys: [.totalFileAllocatedSizeKey]).totalFileAllocatedSize) ?? 0)
    }
    return total
}
