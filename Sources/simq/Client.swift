import Foundation
import SimqCore

struct Client {
    let paths: SimqPaths
    var broker: BrokerClient { BrokerClient(paths: paths) }

    func call(_ req: BrokerRequest) throws -> BrokerResponse {
        let r = try broker.send(req)
        guard r.ok else { throw UsageError(r.error ?? "broker error") }
        return r
    }

    func err(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }

    // MARK: submit

    func buildRequest(_ a: Args) throws -> JobRequest {
        let dir = URL(fileURLWithPath: a.positionals.first ?? FileManager.default.currentDirectoryPath).standardizedFileURL.path
        var cfg = try ProjectConfig.load(from: dir)
        if let s = a.value("scheme") { cfg.scheme = s }
        if let p = a.value("project") { cfg.project = p; cfg.workspace = nil }
        if let w = a.value("workspace") { cfg.workspace = w; cfg.project = nil }
        if let t = a.value("test-plan") { cfg.testPlan = t }
        let spec = try cfg.buildSpec()

        let fpPaths = spec.fingerprintPaths.isEmpty ? nil : spec.fingerprintPaths
        let src = Fingerprint.compute(dir: spec.workdir, paths: fpPaths)
        var source = SourceRef(path: src.gitRoot ?? spec.workdir, repo: src.repo, sha: src.sha, fingerprint: src.fingerprint, dirty: src.dirty)
        // The dirty tree as a patch on sha (untracked files too): what a snapshot build applies, and what a remote
        // worker would need.
        if let root = src.gitRoot, let patch = Fingerprint.fullPatch(root: root) {
            let dir = paths.root.appendingPathComponent("patches")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("\(sha256(patch).prefix(16)).patch")
            if (try? patch.write(to: file)) != nil { source.patchPath = file.path }
        }

        let snapshot = a.has("snapshot") || (cfg.snapshot && !a.has("in-place"))
        if snapshot && src.gitRoot == nil { throw UsageError("--snapshot needs a git checkout (\(spec.workdir) is not in one)") }
        let kindText = a.value("kind") ?? "all"
        guard let kind = TestKind(rawValue: kindText) else { throw UsageError("--kind is all, unit or ui") }
        let only = a.list("only")
        // Default skips from .simq.toml apply only when the caller did not pick tests.
        let skip = a.list("skip") + (only.isEmpty ? cfg.skip : [])
        var req = JobRequest(source: source, build: spec,
                          device: DeviceSpec(model: a.value("device") ?? cfg.device, runtime: a.value("runtime") ?? cfg.runtime),
                          kind: kind, only: only, skip: skip, priority: try a.int("priority") ?? 0,
                          timeout: try a.int("timeout") ?? cfg.timeout ?? 1800,
                          buildTimeout: try a.int("build-timeout") ?? cfg.buildTimeout ?? 3600,
                          testTimeout: try a.int("test-timeout") ?? cfg.testTimeout ?? 600,
                          label: a.value("label") ?? ProcessInfo.processInfo.environment["SIMQ_LABEL"])
        req.snapshot = snapshot ? true : nil
        let shards = try a.int("shards") ?? cfg.shards
        if let shards, shards > 1 { req.shards = shards }
        return req
    }

    func submit(_ argv: [String]) throws -> Int32 {
        let a = try Args(argv, flags: ["wait", "json", "quiet", "dry-run", "snapshot", "in-place"])
        let req = try buildRequest(a)
        if a.has("dry-run") {
            print(String(decoding: try JSON.encoder.encode(req), as: UTF8.self))
            return 0
        }
        let r = try call(BrokerRequest(op: .submit, job: req))
        guard let job = r.job else { throw UsageError("broker returned no job") }
        if !a.has("quiet") {
            err("simq: queued \(job.id) (\(req.build.scheme)\(r.position.map { ", position \($0 + 1)" } ?? ""))")
        }
        if !a.has("wait") {
            if a.has("json") { print(String(decoding: try JSON.encoder.encode(job), as: UTF8.self)) } else { print(job.id) }
            return 0
        }
        return try wait(for: job.id, json: a.has("json"), quiet: a.has("quiet"))
    }

    func waitCommand(_ argv: [String]) throws -> Int32 {
        let a = try Args(argv, flags: ["json", "quiet"])
        guard let id = a.positionals.first else { throw UsageError("usage: simq wait ID") }
        return try wait(for: id, json: a.has("json"), quiet: a.has("quiet"))
    }

    /// Polls the broker until the job is done, printing phase changes to stderr. Survives a broker restart.
    func wait(for id: String, json: Bool, quiet: Bool) throws -> Int32 {
        var last = ""
        var unreachableSince: Date?
        while true {
            let job: Job
            do {
                let r = try broker.send(BrokerRequest(op: .get, id: id))
                guard r.ok, let j = r.job else { throw UsageError(r.error ?? "no job \(id)") }
                job = j
                if unreachableSince != nil { err("simq: broker is back"); unreachableSince = nil }
                let line: String
                switch j.state {
                case .queued: line = "queued" + (r.position.map { " (position \($0 + 1))" } ?? "") + (j.attempts > 0 ? ", retry \(j.attempts + 1)" : "")
                case .running where j.children != nil:
                    let shards = j.children ?? []
                    let done = shards.filter { c in (try? broker.send(BrokerRequest(op: .get, id: c)))?.job?.state == .done }.count
                    line = "running in \(shards.count) shards: \(done)/\(shards.count) done"
                case .running: line = "running on \(j.lease?.worker ?? "?"): \(j.lease?.phase ?? "")"
                case .done: line = ""
                }
                if !quiet && !line.isEmpty && line != last { err("simq: \(line)"); last = line }
            } catch let e as UsageError {
                throw e
            } catch {
                if unreachableSince == nil { err("simq: broker unreachable (\(error)); still waiting"); unreachableSince = Date() }
                if let s = unreachableSince, Date().timeIntervalSince(s) > 600 { throw UsageError("broker unreachable for 10 minutes") }
                sleep(2)
                continue
            }
            if job.state == .done {
                if json { print(String(decoding: try JSON.encoder.encode(job), as: UTF8.self)) } else { printResult(job) }
                return job.result?.status.exitCode ?? 4
            }
            usleep(700_000)
        }
    }

    func printResult(_ job: Job) {
        guard let r = job.result else { print("\(job.id): no result"); return }
        let label: String
        switch r.status {
        case .passed: label = "PASSED"
        case .failed: label = "FAILED"
        case .buildFailed: label = "BUILD FAILED"
        case .timeout: label = "TIMEOUT"
        case .cancelled: label = "CANCELLED"
        case .error: label = "ERROR"
        }
        let t = r.timings
        var times = ["queued \(formatDuration(t.queued))"]
        if r.buildSkipped { times.append("build skipped") } else if t.build != nil { times.append("build \(formatDuration(t.build))") }
        if t.test != nil { times.append("test \(formatDuration(t.test))") }
        times.append("total \(formatDuration(t.total))")
        print("simq \(job.id) \(job.request.build.scheme): \(label) — \(r.summary)")
        print("  \(times.joined(separator: ", "))\(r.worker.map { " on \($0)" } ?? "")")
        if r.sourceDrift { print("  note: the source changed after submitting; this result is for the newer tree") }
        for f in r.failures.prefix(30) {
            print("  ✗ \(f.test)")
            for line in f.message.split(separator: "\n").prefix(4) { print("      \(line)") }
        }
        if r.failures.count > 30 { print("  … \(r.failures.count - 30) more (simq status \(job.id) --json)") }
        for e in r.buildErrors.prefix(20) {
            for line in e.split(separator: "\n").suffix(15) { print("  \(line)") }
        }
        if let x = r.artifacts["xcresult"] { print("  xcresult: \(x)") }
        for k in r.artifacts.keys.filter({ $0.hasPrefix("xcresult.") }).sorted(by: { $0.compare($1, options: .numeric) == .orderedAscending }) {
            print("  xcresult (shard \(k.dropFirst("xcresult.".count))): \(r.artifacts[k]!)")
        }
        if r.status != .passed { print("  logs: simq log \(job.id) [--build]") }
    }

    // MARK: status

    func status(_ argv: [String]) throws -> Int32 {
        let a = try Args(argv, flags: ["json", "all"])
        if let id = a.positionals.first {
            let r = try call(BrokerRequest(op: .get, id: id))
            guard let job = r.job else { return 4 }
            if a.has("json") { print(String(decoding: try JSON.encoder.encode(job), as: UTF8.self)); return 0 }
            print("\(job.id)  \(job.state.rawValue)\(r.position.map { " (position \($0 + 1))" } ?? "")  \(job.request.build.scheme)  \(job.request.build.workdir)")
            if let l = job.request.label { print("  label: \(l)") }
            if let sha = job.request.source.sha { print("  sha: \(sha.prefix(12))\(job.request.source.dirty ? " + local changes" : "")") }
            if !job.request.only.isEmpty { print("  only: \(job.request.only.joined(separator: ", "))") }
            for e in job.events { print("  \(ISO8601DateFormatter().string(from: e.at))  \(e.what)") }
            if job.result != nil { printResult(job) }
            return 0
        }
        let r = try call(BrokerRequest(op: .list, limit: try a.int("limit") ?? 10))
        if a.has("json") {
            struct Out: Encodable { var workers: [WorkerInfo]; var jobs: [Job] }
            print(String(decoding: try JSON.encoder.encode(Out(workers: r.workers ?? [], jobs: r.jobs ?? [])), as: UTF8.self))
            return 0
        }
        let workers = r.workers ?? []
        print("workers (\(workers.count)):")
        if workers.isEmpty { print("  none connected — is a worker running? (simq doctor)") }
        for w in workers {
            let age = Int(Date().timeIntervalSince(w.lastSeen))
            let stale = age > 60 ? "  (last seen \(age)s ago)" : ""
            print("  \(w.id)  \(w.simulator ?? "")  \(w.capabilities.model) iOS \(w.capabilities.runtime)  \(w.job.map { "\($0): \(w.phase ?? "")" } ?? (w.phase ?? "idle"))\(stale)")
        }
        let jobs = r.jobs ?? []
        let active = jobs.filter { $0.state != .done }
        print("queue (\(active.count)):")
        for j in active {
            let what = j.state == .running ? "running \(j.lease?.worker ?? "") \(j.lease?.phase ?? "")" : "queued"
            print("  \(j.id)  \(what)  \(j.request.build.scheme)\(j.request.label.map { "  [\($0)]" } ?? "")")
        }
        let done = jobs.filter { $0.state == .done }
        if !done.isEmpty { print("recent:") }
        for j in done {
            let r = j.result
            print("  \(j.id)  \(r?.status.rawValue ?? "?")  \(j.request.build.scheme)  \(r?.summary ?? "")  \(formatDuration(r?.timings.total))")
        }
        return 0
    }

    // MARK: log / cancel / prune

    func log(_ argv: [String]) throws -> Int32 {
        let a = try Args(argv, flags: ["build", "test", "follow", "path"])
        guard let id = a.positionals.first else { throw UsageError("usage: simq log ID [--build|--test] [--follow]") }
        let r = try call(BrokerRequest(op: .get, id: id))
        guard let job = r.job else { return 4 }
        let dir = paths.artifacts(for: job.id)
        let build = dir.appendingPathComponent("build.log"), test = dir.appendingPathComponent("test.log")
        let file: URL = a.has("build") ? build : a.has("test") ? test :
            (FileManager.default.fileExists(atPath: test.path) ? test : build)
        if a.has("path") { print(file.path); return 0 }
        guard a.has("follow") else {
            guard let data = FileManager.default.contents(atPath: file.path) else {
                err("simq: no \(file.lastPathComponent) yet for \(job.id)"); return job.state == .done ? 4 : 0
            }
            FileHandle.standardOutput.write(data)
            return 0
        }
        var offset: UInt64 = 0
        while true {
            if let h = try? FileHandle(forReadingFrom: file) {
                try? h.seek(toOffset: offset)
                let data = h.readDataToEndOfFile()
                offset += UInt64(data.count)
                FileHandle.standardOutput.write(data)
                try? h.close()
            }
            let state = (try? broker.send(BrokerRequest(op: .get, id: job.id)))?.job?.state
            if state == .done { return 0 }
            sleep(1)
        }
    }

    func cancel(_ argv: [String]) throws -> Int32 {
        let a = try Args(argv, flags: [])
        guard let id = a.positionals.first else { throw UsageError("usage: simq cancel ID") }
        let r = try call(BrokerRequest(op: .cancel, id: id))
        guard let job = r.job else { return 4 }
        print(job.state == .done ? "\(job.id): \(job.result?.status.rawValue ?? "done")" : "\(job.id): cancel requested")
        return 0
    }

    func prune(_ argv: [String]) throws -> Int32 {
        let a = try Args(argv, flags: ["dry-run"])
        let days = try a.int("days") ?? 7
        let r = try call(BrokerRequest(op: .prune, olderThan: Double(days) * 86400))
        print("removed \(r.ids?.count ?? 0) finished job(s) older than \(days) day(s)")
        // DerivedData not built for `--derived-days` (default 14) and not locked by a worker.
        let derivedDays = try a.int("derived-days") ?? 14
        let cutoff = Date().addingTimeInterval(-Double(derivedDays) * 86400)
        var freed = 0
        for dir in (try? FileManager.default.contentsOfDirectory(at: paths.derived, includingPropertiesForKeys: nil)) ?? [] {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let stamp = dir.appendingPathComponent("simq-stamp.json")
            let date = (try? stamp.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? (try? dir.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
            guard date < cutoff else { continue }
            let lock = FileLock(dir.appendingPathComponent("build.lock"))
            guard (try? lock.tryLock()) == true else { continue }
            if !a.has("dry-run") { try? FileManager.default.removeItem(at: dir) }
            lock.unlock()
            freed += 1
            print("removed DerivedData \(dir.lastPathComponent)")
        }
        if freed == 0 { print("no DerivedData older than \(derivedDays) day(s)") }
        // Dirty-tree patches of submitted jobs, kept as long as results are.
        let patchCutoff = Date().addingTimeInterval(-Double(days) * 86400)
        let patchDir = paths.root.appendingPathComponent("patches")
        for f in (try? FileManager.default.contentsOfDirectory(at: patchDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            if let d = try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, d < patchCutoff, !a.has("dry-run") {
                try? FileManager.default.removeItem(at: f)
            }
        }
        return 0
    }
}
