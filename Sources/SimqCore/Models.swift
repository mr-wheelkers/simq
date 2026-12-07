import Foundation

/// Bumped on any incompatible change to the job or result JSON.
public let simqSchemaVersion = 1

public enum TestKind: String, Codable, Sendable, CaseIterable {
    case all, unit, ui
}

/// Where the code comes from. A local worker builds `path` in place; `repo` + `sha` + `patch` are what a
/// remote worker would need to reproduce the tree (recorded now, used later).
public struct SourceRef: Codable, Sendable, Equatable {
    public var path: String
    public var repo: String?
    public var sha: String?
    /// Hash of the dirty tree on top of `sha` (or of the whole tree when it is not a git checkout).
    public var fingerprint: String
    public var dirty: Bool
    /// `git diff --binary HEAD` saved in simq's artifacts at submit time (tracked changes only).
    public var patchPath: String?

    public init(path: String, repo: String? = nil, sha: String? = nil, fingerprint: String, dirty: Bool, patchPath: String? = nil) {
        self.path = path; self.repo = repo; self.sha = sha; self.fingerprint = fingerprint; self.dirty = dirty
        self.patchPath = patchPath
    }
}

/// Fully resolved build recipe: the client reads `.simq.toml`, the worker only follows this.
public struct BuildSpec: Codable, Sendable, Equatable {
    /// Directory xcodebuild runs in (absolute).
    public var workdir: String
    /// `-project` or `-workspace` path relative to `workdir`; nil lets xcodebuild find the only one.
    public var project: String?
    public var workspace: String?
    public var scheme: String
    public var testPlan: String?
    public var configuration: String?
    /// Shell command run in `workdir` before building when the source changed (e.g. `xcodegen`).
    public var generate: String?
    public var buildArgs: [String]
    /// Directories whose content decides whether a rebuild is needed (absolute); empty = `workdir`.
    public var fingerprintPaths: [String]

    public init(workdir: String, project: String? = nil, workspace: String? = nil, scheme: String, testPlan: String? = nil,
                configuration: String? = nil, generate: String? = nil, buildArgs: [String] = [], fingerprintPaths: [String] = []) {
        self.workdir = workdir; self.project = project; self.workspace = workspace; self.scheme = scheme
        self.testPlan = testPlan; self.configuration = configuration; self.generate = generate; self.buildArgs = buildArgs
        self.fingerprintPaths = fingerprintPaths
    }
}

public struct DeviceSpec: Codable, Sendable, Equatable {
    /// Device type name, e.g. "iPhone 17"; nil = whatever the pool runs.
    public var model: String?
    /// Runtime version, e.g. "26.5"; nil = whatever the pool runs.
    public var runtime: String?
    /// "iOS" or "watchOS"; nil = iOS. A job only goes to a worker of its platform.
    public var platform: String?
    public init(model: String? = nil, runtime: String? = nil, platform: String? = nil) {
        self.model = model; self.runtime = runtime; self.platform = platform
    }
}

public struct JobRequest: Codable, Sendable, Equatable {
    public var schema: Int
    public var source: SourceRef
    public var build: BuildSpec
    public var device: DeviceSpec
    public var kind: TestKind
    public var only: [String]
    public var skip: [String]
    public var priority: Int
    /// Wall-clock limit for the test run; the build has its own (`buildTimeout`).
    public var timeout: Int
    public var buildTimeout: Int
    /// Per-test execution allowance handed to XCTest (a hanging test fails instead of hanging the run).
    public var testTimeout: Int?
    /// Kill xcodebuild (build or tests) after this many seconds without output. nil = default (see `idleLimit`),
    /// 0 = off.
    public var idleTimeout: Int?
    public var label: String?
    /// Build a snapshot (sha + patch of the dirty tree, untracked files included) in a simq-owned checkout of the
    /// repository instead of the submitter's directory: one warm DerivedData for every worktree of a repository,
    /// and edits made after submitting do not leak into the run. Needs git. nil = false.
    public var snapshot: Bool?
    /// Split the run over up to this many workers by test class (balanced by recorded durations). nil/1 = one run.
    public var shards: Int?
    /// Set on the jobs a sharded job is split into: the parent's id and this shard's number (1-based).
    public var parent: String?
    public var shardIndex: Int?

    public init(source: SourceRef, build: BuildSpec, device: DeviceSpec = DeviceSpec(), kind: TestKind = .all,
                only: [String] = [], skip: [String] = [], priority: Int = 0, timeout: Int = 1800,
                buildTimeout: Int = 1800, testTimeout: Int? = 600, idleTimeout: Int? = nil, label: String? = nil) {
        self.schema = simqSchemaVersion
        self.source = source; self.build = build; self.device = device; self.kind = kind; self.only = only
        self.skip = skip; self.priority = priority; self.timeout = timeout; self.buildTimeout = buildTimeout
        self.testTimeout = testTimeout; self.idleTimeout = idleTimeout; self.label = label
    }

    /// Seconds without output after which a command of this job counts as hung; nil = no limit. The default
    /// leaves room for one test that runs to its XCTest allowance without printing.
    public var idleLimit: Int? {
        if let t = idleTimeout { return t > 0 ? t : nil }
        return max(900, (testTimeout ?? 600) + 300)
    }
}

public enum JobState: String, Codable, Sendable {
    case queued, running, done
}

public enum ResultStatus: String, Codable, Sendable {
    case passed
    case failed          // tests ran, some failed
    case buildFailed = "build_failed"
    case timeout
    case cancelled
    case error           // infrastructure: simulator, xcodebuild crash, lost worker too often

    /// Exit code of `simq submit --wait`.
    public var exitCode: Int32 {
        switch self {
        case .passed: return 0
        case .failed: return 1
        case .buildFailed: return 2
        case .timeout: return 3
        case .error: return 4
        case .cancelled: return 5
        }
    }
}

public struct Lease: Codable, Sendable, Equatable {
    public var worker: String
    public var expiresAt: Date
    public var phase: String
    /// When the worker's running command last printed (from its heartbeat); nil while no command runs.
    public var lastOutputAt: Date? = nil
}

public struct TestFailure: Codable, Sendable, Equatable {
    public var test: String
    public var target: String?
    public var message: String
    /// Files XCTest attached to this failure (UI failure screenshots, …), exported into the job's artifacts.
    public var attachments: [String]?
    public init(test: String, target: String?, message: String, attachments: [String]? = nil) {
        self.test = test; self.target = target; self.message = message; self.attachments = attachments
    }
}

public struct Timings: Codable, Sendable, Equatable {
    public var queued: Double?
    public var lockWait: Double?
    public var generate: Double?
    public var build: Double?
    public var boot: Double?
    public var test: Double?
    public var total: Double?
    public init() {}
}

public struct JobResult: Codable, Sendable, Equatable {
    public var schema: Int
    public var status: ResultStatus
    public var summary: String
    public var passed: Int
    public var failed: Int
    public var skipped: Int
    public var failures: [TestFailure]
    public var buildErrors: [String]
    public var buildSkipped: Bool
    /// The tree changed between submit and build: results are for the newer tree.
    public var sourceDrift: Bool
    public var builtFingerprint: String?
    public var timings: Timings
    public var worker: String?
    public var device: String?
    public var artifacts: [String: String]

    public init(status: ResultStatus, summary: String, passed: Int = 0, failed: Int = 0, skipped: Int = 0,
                failures: [TestFailure] = [], buildErrors: [String] = [], buildSkipped: Bool = false,
                sourceDrift: Bool = false, builtFingerprint: String? = nil, timings: Timings = Timings(),
                worker: String? = nil, device: String? = nil, artifacts: [String: String] = [:]) {
        self.schema = simqSchemaVersion
        self.status = status; self.summary = summary; self.passed = passed; self.failed = failed
        self.skipped = skipped; self.failures = failures; self.buildErrors = buildErrors
        self.buildSkipped = buildSkipped; self.sourceDrift = sourceDrift; self.builtFingerprint = builtFingerprint
        self.timings = timings; self.worker = worker; self.device = device; self.artifacts = artifacts
    }
}

public struct JobEvent: Codable, Sendable, Equatable {
    public var at: Date
    public var what: String
}

public struct Job: Codable, Sendable, Equatable {
    public var schema: Int
    public var id: String
    public var seq: Int
    public var request: JobRequest
    public var state: JobState
    public var submittedAt: Date
    public var startedAt: Date?
    public var finishedAt: Date?
    public var attempts: Int
    public var lease: Lease?
    public var cancelRequested: Bool
    public var result: JobResult?
    public var events: [JobEvent]
    /// A sharded job's shards; the parent finishes when all of them have.
    public var children: [String]?
}

/// What a worker can run; jobs match on it.
public struct WorkerCapabilities: Codable, Sendable, Equatable {
    public var xcodeBuild: String
    public var runtime: String
    public var model: String
    public var host: String
    /// The simulator platform, "iOS" or "watchOS"; nil (a worker from before pools) = iOS.
    public var platform: String?
    public init(xcodeBuild: String, runtime: String, model: String, host: String, platform: String? = nil) {
        self.xcodeBuild = xcodeBuild; self.runtime = runtime; self.model = model; self.host = host; self.platform = platform
    }

    public func accepts(_ device: DeviceSpec) -> Bool {
        if (device.platform ?? "iOS").caseInsensitiveCompare(platform ?? "iOS") != .orderedSame { return false }
        if let m = device.model, m.caseInsensitiveCompare(model) != .orderedSame { return false }
        if let r = device.runtime, r != runtime { return false }
        return true
    }
}

public struct WorkerInfo: Codable, Sendable, Equatable {
    public var id: String
    public var capabilities: WorkerCapabilities
    public var simulator: String?
    public var lastSeen: Date
    public var job: String?
    public var phase: String?
    public init(id: String, capabilities: WorkerCapabilities, simulator: String? = nil, lastSeen: Date = Date(),
                job: String? = nil, phase: String? = nil) {
        self.id = id; self.capabilities = capabilities; self.simulator = simulator; self.lastSeen = lastSeen
        self.job = job; self.phase = phase
    }
}

public enum JSON {
    public static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    public static let lineEncoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    public static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}
