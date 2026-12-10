import Foundation

/// One request per connection, one JSON line each way. The same messages would travel over HTTP for remote
/// workers; only the transport would change.
public struct BrokerRequest: Codable, Sendable {
    public enum Op: String, Codable, Sendable {
        case ping, submit, get, list, cancel, prune
        case register, claim, heartbeat, report, release, split
    }
    public var schema: Int = simqSchemaVersion
    public var op: Op
    public var job: JobRequest?
    public var id: String?
    public var worker: WorkerInfo?
    public var phase: String?
    /// heartbeat: seconds since the worker's running command last printed (nil when none runs).
    public var idleSeconds: Double?
    public var result: JobResult?
    public var reason: String?
    /// release: false when the worker is only stopping, so the attempt is not counted. nil = true.
    public var countAttempt: Bool?
    public var olderThan: Double?
    /// prune: DerivedData age in seconds (nil = 14 days) and whether to only report.
    public var derivedOlderThan: Double?
    public var dryRun: Bool?
    public var limit: Int?
    /// split: the test groups, one shard each.
    public var groups: [[String]]?

    public init(op: Op, job: JobRequest? = nil, id: String? = nil, worker: WorkerInfo? = nil, phase: String? = nil,
                result: JobResult? = nil, reason: String? = nil, olderThan: Double? = nil, limit: Int? = nil) {
        self.op = op; self.job = job; self.id = id; self.worker = worker; self.phase = phase; self.result = result
        self.reason = reason; self.olderThan = olderThan; self.limit = limit
    }
}

public struct BrokerResponse: Codable, Sendable {
    public var schema: Int = simqSchemaVersion
    public var ok: Bool
    public var error: String?
    public var job: Job?
    public var jobs: [Job]?
    public var workers: [WorkerInfo]?
    public var position: Int?
    public var heartbeat: HeartbeatReply?
    public var ids: [String]?
    public var pruned: PruneReport?
    public var version: String?

    public init(ok: Bool, error: String? = nil) { self.ok = ok; self.error = error }
    public static func failure(_ message: String) -> BrokerResponse { BrokerResponse(ok: false, error: message) }
}

public let simqVersion = "1.0.7"

extension BrokerCore {
    public func handle(_ req: BrokerRequest) -> BrokerResponse {
        if req.schema > simqSchemaVersion {
            return .failure("schema \(req.schema) is newer than this broker's \(simqSchemaVersion); update simq")
        }
        var res = BrokerResponse(ok: true)
        switch req.op {
        case .ping:
            res.version = simqVersion
        case .submit:
            guard let job = req.job else { return .failure("submit needs a job") }
            let j = submit(job)
            res.job = j
            res.position = position(of: j.id)
        case .get:
            guard let id = req.id, let job = get(id) else { return .failure("no job \(req.id ?? "")") }
            res.job = job
            res.position = position(of: job.id)
        case .list:
            res.jobs = list(limit: req.limit ?? 20)
            res.workers = workerList()
        case .cancel:
            guard let id = req.id, let resolved = get(id), let job = cancel(resolved.id) else { return .failure("no job \(req.id ?? "")") }
            res.job = job
        case .prune:
            let report = sweep(resultAge: req.olderThan ?? 7 * 86400, derivedAge: req.derivedOlderThan ?? 14 * 86400,
                               dryRun: req.dryRun ?? false)
            res.ids = report.jobs
            res.pruned = report
        case .register:
            guard let w = req.worker else { return .failure("register needs a worker") }
            registerWorker(w)
        case .claim:
            guard let w = req.worker else { return .failure("claim needs a worker") }
            res.job = claim(worker: w)
        case .heartbeat:
            guard let id = req.id, let w = req.worker else { return .failure("heartbeat needs id and worker") }
            res.heartbeat = heartbeat(jobId: id, workerId: w.id, phase: req.phase ?? "running", idleSeconds: req.idleSeconds)
        case .report:
            guard let id = req.id, let w = req.worker, let r = req.result else { return .failure("report needs id, worker, result") }
            res.ok = report(jobId: id, workerId: w.id, result: r)
            if !res.ok { res.error = "lease not held" }
        case .split:
            guard let id = req.id, let w = req.worker, let g = req.groups, let partial = req.result else { return .failure("split needs id, worker, groups, result") }
            guard let children = split(jobId: id, workerId: w.id, groups: g, partial: partial) else { return .failure("lease not held or fewer than 2 groups") }
            res.jobs = children
        case .release:
            guard let id = req.id, let w = req.worker else { return .failure("release needs id and worker") }
            res.ok = release(jobId: id, workerId: w.id, reason: req.reason ?? "released", countAttempt: req.countAttempt ?? true)
        }
        return res
    }
}
