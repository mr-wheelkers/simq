import Foundation

public enum HeartbeatReply: String, Codable, Sendable {
    /// Keep going; the lease was extended.
    case ok
    /// Someone cancelled the job: stop and report `cancelled`.
    case cancel
    /// The lease is gone (expired and re-queued, or the job is finished): stop and drop the job.
    case lost
}

/// The queue's rules, independent of sockets and processes so they can be tested with a fake clock.
/// Thread-safe: every public method takes the lock.
public final class BrokerCore {
    public let store: JobStore
    public let leaseTTL: TimeInterval
    public let maxAttempts: Int
    private let now: () -> Date
    private let lock = NSLock()
    private var jobs: [String: Job] = [:]
    private var nextSeq = 1
    private var workers: [String: WorkerInfo] = [:]

    public init(store: JobStore, leaseTTL: TimeInterval = 30, maxAttempts: Int = 2, now: @escaping () -> Date = Date.init) {
        self.store = store
        self.leaseTTL = leaseTTL
        self.maxAttempts = maxAttempts
        self.now = now
        for job in store.loadAll() {
            jobs[job.id] = job
            nextSeq = max(nextSeq, job.seq + 1)
        }
        // After a broker restart, running jobs get one fresh lease period: their workers may still be alive and
        // heartbeat again; if they do not, the reaper re-queues the jobs.
        for (id, var job) in jobs where job.state == .running {
            job.lease?.expiresAt = now().addingTimeInterval(leaseTTL)
            jobs[id] = job
            try? store.save(job)
        }
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try body()
    }

    private func persist(_ job: Job) {
        jobs[job.id] = job
        do { try store.save(job) } catch { Log.error("broker: could not save job \(job.id): \(error)") }
    }

    private static let idFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f
    }()

    public func submit(_ request: JobRequest) -> Job {
        locked {
            let at = now()
            let id = "\(Self.idFormatter.string(from: at))-\(String(format: "%04x", UInt16.random(in: 0...UInt16.max)))"
            let job = Job(schema: simqSchemaVersion, id: id, seq: nextSeq, request: request, state: .queued,
                          submittedAt: at, startedAt: nil, finishedAt: nil, attempts: 0, lease: nil,
                          cancelRequested: false, result: nil, events: [JobEvent(at: at, what: "submitted")])
            nextSeq += 1
            persist(job)
            return job
        }
    }

    /// Queued jobs in the order they will be handed out: higher priority first, then FIFO.
    private func queueOrder() -> [Job] {
        jobs.values.filter { $0.state == .queued }.sorted {
            $0.request.priority != $1.request.priority ? $0.request.priority > $1.request.priority : $0.seq < $1.seq
        }
    }

    public func claim(worker: WorkerInfo) -> Job? {
        locked {
            var info = worker
            info.lastSeen = now()
            guard var job = queueOrder().first(where: { worker.capabilities.accepts($0.request.device) }) else {
                info.job = nil; info.phase = "idle"
                workers[worker.id] = info
                return nil
            }
            let at = now()
            job.state = .running
            job.attempts += 1
            job.startedAt = job.startedAt ?? at
            job.lease = Lease(worker: worker.id, expiresAt: at.addingTimeInterval(leaseTTL), phase: "claimed")
            job.events.append(JobEvent(at: at, what: "claimed by \(worker.id) (attempt \(job.attempts))"))
            info.job = job.id; info.phase = "claimed"
            workers[worker.id] = info
            persist(job)
            return job
        }
    }

    public func heartbeat(jobId: String, workerId: String, phase: String, idleSeconds: Double? = nil) -> HeartbeatReply {
        locked {
            let at = now()
            workers[workerId]?.lastSeen = at
            guard var job = jobs[jobId], job.state == .running, job.lease?.worker == workerId else { return .lost }
            if job.lease?.phase != phase { job.events.append(JobEvent(at: at, what: phase)) }
            job.lease = Lease(worker: workerId, expiresAt: at.addingTimeInterval(leaseTTL), phase: phase,
                              lastOutputAt: idleSeconds.map { at.addingTimeInterval(-$0) })
            workers[workerId]?.job = jobId
            workers[workerId]?.phase = phase
            persist(job)
            return job.cancelRequested ? .cancel : .ok
        }
    }

    /// Accepts a result only from the worker holding the lease; a stale worker's late report is ignored.
    @discardableResult
    public func report(jobId: String, workerId: String, result: JobResult) -> Bool {
        locked {
            guard var job = jobs[jobId], job.state == .running, job.lease?.worker == workerId else { return false }
            let at = now()
            job.state = .done
            job.finishedAt = at
            job.lease = nil
            var r = result
            r.timings.queued = job.startedAt.map { $0.timeIntervalSince(job.submittedAt) }
            job.result = r
            job.events.append(JobEvent(at: at, what: "finished: \(result.status.rawValue)"))
            workers[workerId]?.job = nil
            workers[workerId]?.phase = "idle"
            persist(job)
            finishParentIfDoneLocked(job)
            return true
        }
    }

    /// A worker built a sharded job and split its tests into `groups`: the job becomes a parent without a lease,
    /// and one queued child per group goes ahead of other queued work. `partial` carries the parent's own
    /// timings (build, lock wait) and artifacts. Returns the children.
    public func split(jobId: String, workerId: String, groups: [[String]], partial: JobResult) -> [Job]? {
        locked {
            guard var parent = jobs[jobId], parent.state == .running, parent.lease?.worker == workerId, groups.count > 1 else { return nil }
            let at = now()
            var children: [Job] = []
            for (i, group) in groups.enumerated() {
                var req = parent.request
                req.only = group
                req.shards = nil
                req.parent = parent.id
                req.shardIndex = i + 1
                req.priority = parent.request.priority + 100
                req.label = "\(parent.request.label.map { $0 + " " } ?? "")[shard \(i + 1)/\(groups.count)]"
                let child = Job(schema: simqSchemaVersion, id: "\(parent.id).\(i + 1)", seq: nextSeq, request: req, state: .queued,
                                submittedAt: at, startedAt: nil, finishedAt: nil, attempts: 0, lease: nil,
                                cancelRequested: parent.cancelRequested, result: nil,
                                events: [JobEvent(at: at, what: "shard \(i + 1)/\(groups.count) of \(parent.id): \(group.count) class(es)")])
                nextSeq += 1
                persist(child)
                children.append(child)
            }
            parent.lease = nil
            parent.children = children.map(\.id)
            parent.result = partial
            parent.events.append(JobEvent(at: at, what: "split by \(workerId) into \(groups.count) shards"))
            workers[workerId]?.job = nil
            workers[workerId]?.phase = "idle"
            persist(parent)
            return children
        }
    }

    /// When the last shard of a parent is done, folds the shards' results into the parent's.
    private func finishParentIfDoneLocked(_ child: Job) {
        guard let pid = child.request.parent, var parent = jobs[pid], parent.state == .running, let ids = parent.children else { return }
        let shards = ids.compactMap { jobs[$0] }
        guard shards.count == ids.count, shards.allSatisfy({ $0.state == .done }) else { return }
        let results = shards.compactMap(\.result)
        let at = now()
        let partial = parent.result
        let statuses = Set(results.map(\.status))
        let status: ResultStatus = parent.cancelRequested ? .cancelled
            : [.buildFailed, .error, .timeout, .failed, .cancelled].first(where: statuses.contains) ?? .passed
        var r = JobResult(status: status, summary: "")
        r.passed = results.reduce(0) { $0 + $1.passed }
        r.failed = results.reduce(0) { $0 + $1.failed }
        r.skipped = results.reduce(0) { $0 + $1.skipped }
        r.failures = results.flatMap(\.failures)
        r.buildErrors = results.flatMap(\.buildErrors)
        r.buildSkipped = partial?.buildSkipped ?? false
        r.sourceDrift = (partial?.sourceDrift ?? false) || results.contains { $0.sourceDrift }
        r.builtFingerprint = partial?.builtFingerprint
        r.worker = Set(results.compactMap(\.worker)).sorted().joined(separator: ", ")
        r.device = Set(results.compactMap(\.device)).sorted().joined(separator: ", ")
        r.timings = partial?.timings ?? Timings()
        r.timings.test = results.compactMap(\.timings.test).max()  // shards run side by side: the slowest one counts
        r.timings.total = parent.startedAt.map { at.timeIntervalSince($0) }
        r.timings.queued = parent.startedAt.map { $0.timeIntervalSince(parent.submittedAt) }
        r.artifacts = partial?.artifacts ?? [:]
        for (i, shard) in shards.enumerated() {
            for (k, v) in shard.result?.artifacts ?? [:] where k == "xcresult" || k == "testLog" { r.artifacts["\(k).\(i + 1)"] = v }
        }
        let counts = r.failed > 0 ? "\(r.failed) failed, \(r.passed) passed" : "\(r.passed) passed"
        let odd = shards.filter { $0.result?.status != .passed && $0.result?.status != .failed }
            .map { "shard \($0.request.shardIndex ?? 0): \($0.result?.status.rawValue ?? "?") — \($0.result?.summary ?? "")" }
        r.summary = "\(counts) in \(shards.count) shards" + (odd.isEmpty ? "" : " (\(odd.joined(separator: "; ")))")
        parent.state = .done
        parent.finishedAt = at
        parent.result = r
        parent.events.append(JobEvent(at: at, what: "finished: \(status.rawValue) (all \(shards.count) shards done)"))
        persist(parent)
    }

    /// Puts a running job back in the queue. `countAttempt: false` is for a worker that is only shutting down
    /// (the job did nothing wrong), so restarts do not use up the job's attempts.
    @discardableResult
    public func release(jobId: String, workerId: String, reason: String, countAttempt: Bool = true) -> Bool {
        locked {
            guard var job = jobs[jobId], job.state == .running, job.lease?.worker == workerId else { return false }
            if !countAttempt { job.attempts = max(0, job.attempts - 1) }
            requeueLocked(job, reason: "released by \(workerId): \(reason)")
            workers[workerId]?.job = nil
            return true
        }
    }

    private func requeueLocked(_ job: Job, reason: String) {
        var job = job
        let at = now()
        job.lease = nil
        if job.cancelRequested {
            job.state = .done
            job.finishedAt = at
            job.result = JobResult(status: .cancelled, summary: "cancelled")
            job.events.append(JobEvent(at: at, what: "\(reason); cancelled"))
        } else if job.attempts >= maxAttempts {
            job.state = .done
            job.finishedAt = at
            job.result = JobResult(status: .error, summary: "gave up after \(job.attempts) attempts: \(reason)")
            job.events.append(JobEvent(at: at, what: "\(reason); giving up"))
        } else {
            job.state = .queued
            job.events.append(JobEvent(at: at, what: "\(reason); re-queued"))
        }
        persist(job)
        if job.state == .done { finishParentIfDoneLocked(job) }
    }

    /// How long past a job's idle limit the broker waits before taking the job away itself: the worker's own
    /// idle kill normally fires first; this catches a worker whose heartbeat lives on while its command is stuck.
    public static let idleGrace: TimeInterval = 300

    /// Re-queues running jobs whose lease ran out (their worker died) or whose command has printed nothing for
    /// longer than the job's idle limit plus `idleGrace` (hung). Returns their ids.
    @discardableResult
    public func reap() -> [String] {
        locked {
            let at = now()
            var reaped: [String] = []
            for job in jobs.values where job.state == .running && job.children == nil {
                if let lease = job.lease, lease.expiresAt > at {
                    guard let last = lease.lastOutputAt, let limit = job.request.idleLimit,
                          at.timeIntervalSince(last) > Double(limit) + Self.idleGrace else { continue }
                    // The next heartbeat answers `lost`, so the worker kills the command and drops the job.
                    requeueLocked(job, reason: "no output on \(lease.worker) for \(formatDuration(at.timeIntervalSince(last)))")
                    reaped.append(job.id)
                    continue
                }
                requeueLocked(job, reason: "lease of \(job.lease?.worker ?? "?") expired")
                reaped.append(job.id)
            }
            return reaped.sorted()
        }
    }

    public func cancel(_ id: String) -> Job? {
        locked { cancelLocked(id) }
    }

    private func cancelLocked(_ id: String) -> Job? {
        do {
            guard var job = jobs[id] else { return nil }
            let at = now()
            if let children = job.children, job.state == .running {
                job.cancelRequested = true
                job.events.append(JobEvent(at: at, what: "cancel requested (all shards)"))
                persist(job)
                for c in children { _ = cancelLocked(c) }
                return jobs[id]
            }
            switch job.state {
            case .queued:
                job.state = .done
                job.finishedAt = at
                job.cancelRequested = true
                job.result = JobResult(status: .cancelled, summary: "cancelled before it started")
                job.events.append(JobEvent(at: at, what: "cancelled"))
            case .running:
                job.cancelRequested = true
                job.events.append(JobEvent(at: at, what: "cancel requested"))
            case .done:
                return job
            }
            persist(job)
            if job.state == .done { finishParentIfDoneLocked(job) }
            return jobs[id]
        }
    }

    public func get(_ id: String) -> Job? {
        locked {
            if let job = jobs[id] { return job }
            // Accept a unique suffix or prefix, so `simq log 3f2a` works.
            let matches = jobs.keys.filter { $0.hasSuffix(id) || $0.hasPrefix(id) }
            return matches.count == 1 ? jobs[matches[0]] : nil
        }
    }

    /// Position in the queue (0 = next), or nil when not queued.
    public func position(of id: String) -> Int? {
        locked { queueOrder().firstIndex { $0.id == id } }
    }

    public func list(limit: Int = 20) -> [Job] {
        locked {
            let active = jobs.values.filter { $0.state != .done }.sorted { $0.seq < $1.seq }
            let done = jobs.values.filter { $0.state == .done }.sorted { $0.seq > $1.seq }.prefix(limit)
            return active + done
        }
    }

    public func workerList() -> [WorkerInfo] {
        locked { workers.values.sorted { $0.id < $1.id } }
    }

    public func registerWorker(_ info: WorkerInfo) {
        locked {
            var info = info
            info.lastSeen = now()
            workers[info.id] = info
        }
    }

    /// Removes finished jobs older than `age` and their artifacts. Returns the removed ids.
    public func prune(olderThan age: TimeInterval) -> [String] {
        locked {
            let cutoff = now().addingTimeInterval(-age)
            var removed: [String] = []
            for job in jobs.values where job.state == .done && (job.finishedAt ?? job.submittedAt) < cutoff {
                store.delete(job.id)
                try? FileManager.default.removeItem(at: store.paths.artifacts(for: job.id))
                jobs[job.id] = nil
                removed.append(job.id)
            }
            return removed.sorted()
        }
    }
}
