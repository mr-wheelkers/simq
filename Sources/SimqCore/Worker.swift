import Foundation

/// What a worker needs from simulators; the real one is `SimPool`, tests use `FakeSimulators`.
public protocol SimulatorProvider: AnyObject {
    /// The model, runtime version and platform of worker `index`'s simulator.
    func describe(index: Int) throws -> (model: String, runtime: String, platform: String)
    /// The name of worker `index`'s simulator.
    func simulatorName(index: Int) -> String
    func bootHealthy(index: Int, startLevel: Int) throws -> (SimDevice, [String])
    func shutdown(index: Int)
}

extension SimPool: SimulatorProvider {
    public func describe(index: Int) throws -> (model: String, runtime: String, platform: String) {
        let slot = config.slot(index)
        let r = try resolveRuntime(slot)
        return (slot.model, r.version, r.platform)
    }
    public func simulatorName(index: Int) -> String { config.slot(index).simulatorName }
    public func shutdown(index: Int) {
        if let d = try? device(for: index) { simctl.shutdown(d) }
    }
}

/// No simulators at all: for tests that run a fake xcodebuild (`SIMQ_FAKE_SIMULATORS=1`).
public final class FakeSimulators: SimulatorProvider {
    public let config: PoolConfig
    public init(config: PoolConfig = PoolConfig()) { self.config = config }
    public func describe(index: Int) throws -> (model: String, runtime: String, platform: String) {
        let slot = config.slot(index)
        let watch = slot.model.hasPrefix("Apple Watch")
        return (slot.model, "26.5", watch ? "watchOS" : "iOS")
    }
    public func simulatorName(index: Int) -> String { config.slot(index).simulatorName }
    public func bootHealthy(index: Int, startLevel: Int) throws -> (SimDevice, [String]) {
        (SimDevice(name: simulatorName(index: index), udid: "FAKE-\(index)", state: "Booted", runtime: "fake"), startLevel > 0 ? ["fake heal"] : [])
    }
    public func shutdown(index: Int) {}
}

public protocol BrokerLink: AnyObject {
    func send(_ request: BrokerRequest) throws -> BrokerResponse
}

extension BrokerClient: BrokerLink {}

/// Answers in-process, for tests.
public final class DirectLink: BrokerLink {
    public let core: BrokerCore
    public init(_ core: BrokerCore) { self.core = core }
    public func send(_ request: BrokerRequest) throws -> BrokerResponse { core.handle(request) }
}

/// Recorded next to a DerivedData directory: what source and settings it was built from.
struct BuildStamp: Codable {
    var key: String
    var fingerprint: String
    var xctestrun: String
    var builtAt: Date
}

/// Runs one job: build-for-testing (unless the stamp says the products are current), then
/// test-without-building on the worker's simulator, then reads the result bundle.
public final class JobExecutor {
    public let paths: SimqPaths
    public let config: PoolConfig
    public let index: Int
    public let sims: SimulatorProvider
    public let runner: CommandRunner
    public let workerId: String
    public let xcodeBuild: String
    public var onPhase: (String) -> Void = { _ in }
    /// Set after a timeout or infrastructure failure: the next boot starts by healing.
    public var simulatorNeedsHeal = false
    /// Set by `execute` when it split a sharded job instead of running it: the groups to hand to the broker.
    public var pendingSplit: [[String]]?

    public init(paths: SimqPaths, config: PoolConfig, index: Int, sims: SimulatorProvider, runner: CommandRunner,
                workerId: String, xcodeBuild: String) {
        self.paths = paths; self.config = config; self.index = index; self.sims = sims; self.runner = runner
        self.workerId = workerId; self.xcodeBuild = xcodeBuild
    }

    public static func derivedKey(_ spec: BuildSpec) -> String {
        let safe = spec.scheme.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? String($0) : "_" }.joined()
        let id = [spec.workdir, spec.project ?? "", spec.workspace ?? "", spec.scheme].joined(separator: "\n")
        return "\(safe)-\(sha256(id).prefix(12))"
    }

    private func stampKey(_ req: JobRequest, fingerprint: String, runtime: String) -> String {
        let b = req.build
        return sha256([fingerprint, xcodeBuild, runtime, b.scheme, b.testPlan ?? "", b.configuration ?? "",
                       b.project ?? "", b.workspace ?? "", b.buildArgs.joined(separator: "\u{1}")].joined(separator: "\n"))
    }

    private func readStamp(_ url: URL) -> BuildStamp? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSON.decoder.decode(BuildStamp.self, from: data)
    }

    private func containerArgs(_ b: BuildSpec) -> [String] {
        var args: [String] = []
        if let w = b.workspace { args += ["-workspace", w] } else if let p = b.project { args += ["-project", p] }
        args += ["-scheme", b.scheme]
        if let t = b.testPlan { args += ["-testPlan", t] }
        if let c = b.configuration { args += ["-configuration", c] }
        return args
    }

    private func newestXCTestRun(in products: URL, testPlan: String?) -> URL? {
        let files = (try? FileManager.default.contentsOfDirectory(at: products, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let runs = files.filter { $0.pathExtension == "xctestrun" && (testPlan == nil || $0.lastPathComponent.contains("_\(testPlan!)_")) }
        return runs.max {
            let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return a < b
        }
    }

    private func tail(_ url: URL, lines: Int = 30) -> String {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return text.split(separator: "\n", omittingEmptySubsequences: false).suffix(lines).joined(separator: "\n")
    }

    public func execute(_ job: Job) -> JobResult {
        var req = job.request
        let started = Date()
        var timings = Timings()
        let art = paths.artifacts(for: job.id)
        try? FileManager.default.createDirectory(at: art, withIntermediateDirectories: true)
        let buildLog = art.appendingPathComponent("build.log")
        let testLog = art.appendingPathComponent("test.log")
        let bundle = art.appendingPathComponent("Test.xcresult")
        var artifacts = ["buildLog": buildLog.path, "testLog": testLog.path, "dir": art.path]
        var notes: [String] = []
        func result(_ status: ResultStatus, _ summary: String, _ fill: (inout JobResult) -> Void = { _ in }) -> JobResult {
            timings.total = Date().timeIntervalSince(started)
            var r = JobResult(status: status, summary: summary, timings: timings, worker: workerId,
                              device: sims.simulatorName(index: index), artifacts: artifacts)
            fill(&r)
            if !notes.isEmpty { r.summary += " (\(notes.joined(separator: "; ")))" }
            return r
        }

        if req.schema > simqSchemaVersion {
            return result(.error, "job schema \(req.schema) is newer than this worker's \(simqSchemaVersion)")
        }
        let idle = req.idleLimit.map { TimeInterval($0) }
        func silent(_ what: String) -> String { "\(what) printed nothing for \(formatDuration(idle)); killed as hung" }

        // The simulator first: the build's -destination is this device.
        onPhase("booting simulator")
        let bootStart = Date()
        let device: SimDevice
        do {
            let (d, healed) = try sims.bootHealthy(index: index, startLevel: simulatorNeedsHeal ? 1 : 0)
            device = d
            notes += healed
            simulatorNeedsHeal = false
        } catch {
            simulatorNeedsHeal = true
            return result(.error, "simulator would not boot: \(error)")
        }
        timings.boot = Date().timeIntervalSince(bootStart)
        let described = try? sims.describe(index: index)
        let runtime = described?.runtime ?? "?"
        let destination = "platform=\(described?.platform ?? "iOS") Simulator,id=\(device.udid)"

        // Snapshot jobs build in simq's own checkout of the repository: same path for every worktree, so one warm
        // DerivedData; the user's directory is only read (objects shared through git alternates).
        let snapshotRoot: URL? = req.snapshot == true ? Self.checkoutRoot(paths: paths, source: req.source) : nil
        if let snapshotRoot {
            let map = { (p: String) in snapshotRoot.appendingPathComponent(Self.relative(p, to: req.source.path)).standardizedFileURL.path }
            req.build.workdir = map(req.build.workdir)
            req.build.fingerprintPaths = req.build.fingerprintPaths.map(map)
            artifacts["checkout"] = snapshotRoot.path
        }

        let dd = paths.derived.appendingPathComponent(Self.derivedKey(req.build))
        let stampURL = dd.appendingPathComponent("simq-stamp.json")
        let projectLock = FileLock(dd.appendingPathComponent("build.lock"))
        defer { projectLock.unlock() }

        var xctestrun: URL?
        var buildSkipped = false
        var drift = false
        var builtFingerprint: String?
        let lockStart = Date()
        // Snapshot jobs are keyed by the submitter's fingerprint of exactly the sha + patch they carry, so "is the
        // build current?" never needs the shared checkout. In place, the tree on disk is what counts.
        let fpPaths = req.build.fingerprintPaths.isEmpty ? nil : req.build.fingerprintPaths
        func currentFingerprint() -> String {
            snapshotRoot != nil ? req.source.fingerprint : Fingerprint.compute(dir: req.build.workdir, paths: fpPaths).fingerprint
        }
        // The tests run from an APFS clone of the products (instant, no extra disk until DerivedData changes),
        // so the project lock is held only to check, build and clone: shards really run side by side, and a
        // rebuild for another tree does not wait out a long test run.
        let products = dd.appendingPathComponent("Build/Products")
        let clone = art.appendingPathComponent("Products")
        defer { try? FileManager.default.removeItem(at: clone) }
        func cloneProducts(_ run: URL) -> URL? {
            try? FileManager.default.removeItem(at: clone)
            guard CommandRunner().run("/bin/cp", ["-cR", products.path, clone.path], timeout: 600).status == 0 else { return nil }
            return clone.appendingPathComponent(run.lastPathComponent)
        }
        func currentRun(_ key: String) -> URL? {
            guard let stamp = readStamp(stampURL), stamp.key == key, FileManager.default.fileExists(atPath: stamp.xctestrun) else { return nil }
            return URL(fileURLWithPath: stamp.xctestrun)
        }

        onPhase("waiting for build lock")
        let fp0 = currentFingerprint()
        let key0 = stampKey(req, fingerprint: fp0, runtime: runtime)
        do { try projectLock.lock(shared: true) } catch { return result(.error, "build lock: \(error)") }
        if let run = currentRun(key0) {
            buildSkipped = true
            builtFingerprint = fp0
            drift = snapshotRoot == nil && fp0 != req.source.fingerprint
            xctestrun = cloneProducts(run)
        }
        projectLock.unlock()
        timings.lockWait = Date().timeIntervalSince(lockStart)

        if xctestrun == nil && !buildSkipped {
            onPhase("waiting for build lock")
            do { try projectLock.lock(shared: false) } catch { return result(.error, "build lock: \(error)") }
            timings.lockWait = Date().timeIntervalSince(lockStart)
            if runner.isCancelled { return result(.cancelled, "cancelled") }
            var fp = currentFingerprint()
            var key = stampKey(req, fingerprint: fp, runtime: runtime)
            if currentRun(key) != nil {
                buildSkipped = true  // another worker built it while we waited
            } else {
                // The checkout is shared by every snapshot job of this repository, whatever its build key: hold it
                // from writing the snapshot until the build has read it.
                let checkoutLock = FileLock(snapshotRoot.map { $0.appendingPathExtension("lock") } ?? dd.appendingPathComponent("unused.lock"))
                defer { checkoutLock.unlock() }
                if let snapshotRoot {
                    onPhase("waiting for the checkout")
                    do { try checkoutLock.lock() } catch { return result(.error, "checkout lock: \(error)") }
                    onPhase("preparing snapshot")
                    if let problem = prepareSnapshot(req.source, at: snapshotRoot, log: buildLog) {
                        return result(.error, "snapshot: \(problem)") { $0.buildErrors = [tail(buildLog, lines: 15)] }
                    }
                } else {
                    fp = currentFingerprint()
                    key = stampKey(req, fingerprint: fp, runtime: runtime)
                }
                try? FileManager.default.removeItem(at: stampURL)
                let globalLock = FileLock(paths.globalBuildLock)
                if config.maxConcurrentBuilds <= 1 {
                    onPhase("waiting for a build slot")
                    try? globalLock.lock()
                }
                defer { globalLock.unlock() }
                if let gen = req.build.generate {
                    onPhase("generating project")
                    let g = runner.run("/bin/sh", ["-c", gen], cwd: req.build.workdir, log: buildLog, timeout: 600, idleTimeout: idle)
                    timings.generate = g.duration
                    if g.cancelled { return result(.cancelled, "cancelled") }
                    if g.status != 0 || g.timedOut {
                        return result(.buildFailed, "generate command failed: \(gen) (exit \(g.status))") {
                            $0.buildErrors = [tail(buildLog, lines: 15)]
                        }
                    }
                }
                onPhase("building")
                for old in (try? FileManager.default.contentsOfDirectory(at: products, includingPropertiesForKeys: nil)) ?? []
                where old.pathExtension == "xctestrun" { try? FileManager.default.removeItem(at: old) }
                let args = ["build-for-testing"] + containerArgs(req.build) +
                    ["-destination", destination, "-derivedDataPath", dd.path] + req.build.buildArgs
                let b = runner.run(config.xcodebuild, args, cwd: req.build.workdir, log: buildLog,
                                   timeout: TimeInterval(req.buildTimeout), idleTimeout: idle)
                timings.build = (timings.build ?? 0) + b.duration
                if b.cancelled { return result(.cancelled, "cancelled during build") }
                if b.idleTimedOut { return result(.timeout, silent("build")) { $0.buildErrors = [tail(buildLog, lines: 15)] } }
                if b.timedOut { return result(.timeout, "build timed out after \(formatDuration(Double(req.buildTimeout)))") }
                let logText = (try? String(contentsOf: buildLog, encoding: .utf8)) ?? ""
                let built = snapshotRoot == nil && fp != req.source.fingerprint
                guard b.status == 0, let run = newestXCTestRun(in: products, testPlan: req.build.testPlan) else {
                    let errs = buildErrors(fromLog: logText)
                    return result(.buildFailed, "build failed (exit \(b.status))") {
                        $0.buildErrors = errs.isEmpty ? [tail(buildLog, lines: 15)] : errs
                        $0.sourceDrift = built
                    }
                }
                let stamp = BuildStamp(key: key, fingerprint: fp, xctestrun: run.path, builtAt: Date())
                try? atomicWrite(JSON.encoder.encode(stamp), to: stampURL)
            }
            builtFingerprint = fp
            drift = snapshotRoot == nil && fp != req.source.fingerprint
            xctestrun = currentRun(key).flatMap(cloneProducts)
            projectLock.unlock()
        }
        guard let xctestrun else { return result(.error, "could not clone the built products for testing") }
        artifacts["xctestrun"] = xctestrun.path

        let filters: [String]
        do {
            filters = try XCTestRunInfo.read(xctestrun).filterArgs(kind: req.kind, only: req.only, skip: req.skip)
        } catch {
            return result(.error, "could not read \(xctestrun.lastPathComponent): \(error)")
        }

        var testArgs = ["test-without-building", "-xctestrun", xctestrun.path,
                        "-destination", destination,
                        "-resultBundlePath", bundle.path,
                        // One simulator per worker; parallelism comes from the pool, not from xcodebuild's clones.
                        "-parallel-testing-enabled", "NO"]
        if let t = req.testTimeout {
            testArgs += ["-test-timeouts-enabled", "YES", "-default-test-execution-time-allowance", "\(t)",
                         "-maximum-test-execution-time-allowance", "\(t)"]
        }
        testArgs += filters

        pendingSplit = nil
        if let n = req.shards, n > 1, req.parent == nil {
            onPhase("listing tests")
            switch planShards(n, xctestrun: xctestrun, destination: destination, filters: filters, dd: dd, stampURL: stampURL, log: testLog) {
            case .success(let groups) where groups.count > 1:
                pendingSplit = groups
                return result(.passed, "split into \(groups.count) shards") { r in
                    r.buildSkipped = buildSkipped; r.sourceDrift = drift; r.builtFingerprint = builtFingerprint
                }
            case .success:
                notes.append("one test class: not sharded")
            case .failure(let problem):
                notes.append("not sharded: \(problem)")
            }
        }

        for attempt in 1...2 {
            if attempt > 1 {
                onPhase("healing simulator")
                do {
                    let (_, healed) = try sims.bootHealthy(index: index, startLevel: 1)
                    notes += healed
                } catch {
                    simulatorNeedsHeal = true
                    return result(.error, "simulator would not boot after a failed run: \(error)")
                }
            }
            try? FileManager.default.removeItem(at: bundle)
            onPhase("testing")
            let t = runner.run(config.xcodebuild, testArgs, cwd: req.build.workdir, log: testLog, timeout: TimeInterval(req.timeout),
                               idleTimeout: idle)
            timings.test = (timings.test ?? 0) + t.duration
            if t.cancelled {
                sims.shutdown(index: index)
                return result(.cancelled, "cancelled during tests")
            }
            if t.timedOut {
                simulatorNeedsHeal = true
                let summary = readSummary(bundle)
                return result(.timeout, t.idleTimedOut ? silent("the test run") : "tests timed out after \(formatDuration(Double(req.timeout)))") { r in
                    if let s = summary { r.passed = s.passed; r.failed = s.failed; r.failures = s.failures }
                    r.buildSkipped = buildSkipped; r.sourceDrift = drift; r.builtFingerprint = builtFingerprint
                }
            }
            if let s = readSummary(bundle), s.total > 0 || t.status == 0 {
                artifacts["xcresult"] = bundle.path
                let status: ResultStatus = s.total == 0 ? .error : (s.failed > 0 || s.result == "Failed" ? .failed : .passed)
                let text: String
                switch status {
                case .passed: text = "\(s.passed) passed" + (s.skipped > 0 ? ", \(s.skipped) skipped" : "")
                case .failed: text = "\(s.failed) failed, \(s.passed) passed" + (s.skipped > 0 ? ", \(s.skipped) skipped" : "")
                default: text = "no tests ran (check --only / --kind)"
                }
                recordDurations(bundle, into: dd.appendingPathComponent("durations.json"))
                var failures = s.failures
                if !failures.isEmpty, let files = exportFailureAttachments(bundle, to: art.appendingPathComponent("attachments")) {
                    failures = AttachmentManifest.attach(files, to: failures)
                    artifacts["attachments"] = art.appendingPathComponent("attachments").path
                }
                return result(status, text) { r in
                    r.passed = s.passed; r.failed = s.failed; r.skipped = s.skipped; r.failures = failures
                    r.buildSkipped = buildSkipped; r.sourceDrift = drift; r.builtFingerprint = builtFingerprint
                }
            }
            Log.error("test run without a usable result bundle (exit \(t.status)), attempt \(attempt)")
            notes.append("test run \(attempt) produced no results (exit \(t.status))")
        }
        simulatorNeedsHeal = true
        return result(.error, "tests did not produce results") { r in
            r.buildErrors = [tail(testLog, lines: 25)]
            r.buildSkipped = buildSkipped; r.sourceDrift = drift
        }
    }

    static func relative(_ path: String, to root: String) -> String {
        let p = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        let r = URL(fileURLWithPath: root).standardizedFileURL.resolvingSymlinksInPath().path
        return p == r ? "" : p.hasPrefix(r + "/") ? String(p.dropFirst(r.count + 1)) : p
    }

    /// One checkout per repository (by remote URL, else by its shared git dir), used by all of its worktrees.
    public static func checkoutRoot(paths: SimqPaths, source: SourceRef) -> URL {
        let common = shell(Fingerprint.git, ["-C", source.path, "rev-parse", "--path-format=absolute", "--git-common-dir"])
        let commonDir = common.status == 0 ? URL(fileURLWithPath: common.output).resolvingSymlinksInPath() : nil
        let id = source.repo ?? commonDir?.path ?? URL(fileURLWithPath: source.path).standardizedFileURL.path
        // Name it after the main checkout (the directory holding .git), not after whichever worktree came first.
        let name = (commonDir?.lastPathComponent == ".git" ? commonDir?.deletingLastPathComponent() : nil)?.lastPathComponent
            ?? URL(fileURLWithPath: source.path).lastPathComponent
        return paths.root.appendingPathComponent("checkouts/\(name)-\(sha256(id).prefix(10))")
    }

    /// Makes `root` hold exactly `sha` + the job's patch. Returns a problem, or nil.
    func prepareSnapshot(_ source: SourceRef, at root: URL, log: URL) -> String? {
        let git = Fingerprint.git
        guard let sha = source.sha else { return "the job has no git sha" }
        func run(_ args: [String]) -> Bool { runner.run(git, args, log: log, timeout: 600).status == 0 }
        if !FileManager.default.fileExists(atPath: root.appendingPathComponent(".git").path) {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.createDirectory(at: root.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard run(["clone", "--quiet", "--shared", "--no-checkout", source.path, root.path]) else { return "git clone \(source.path) failed" }
        }
        // This job's repository may be another clone of the same remote: borrow its objects too.
        let common = shell(git, ["-C", source.path, "rev-parse", "--path-format=absolute", "--git-common-dir"])
        if common.status == 0 {
            let objects = URL(fileURLWithPath: common.output).appendingPathComponent("objects").path
            let alternates = root.appendingPathComponent(".git/objects/info/alternates")
            let existing = (try? String(contentsOf: alternates, encoding: .utf8)) ?? ""
            if !existing.split(separator: "\n").contains(Substring(objects)) {
                try? FileManager.default.createDirectory(at: alternates.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? (existing + (existing.isEmpty || existing.hasSuffix("\n") ? "" : "\n") + objects + "\n").write(to: alternates, atomically: true, encoding: .utf8)
            }
        }
        // Only files that differ are rewritten, so Xcode's incremental build stays incremental. Ignored files
        // (generated projects, build output) stay.
        guard run(["-C", root.path, "checkout", "--quiet", "--force", "--detach", sha]) else { return "git checkout \(sha.prefix(12)) failed" }
        guard run(["-C", root.path, "clean", "-fdq"]) else { return "git clean failed" }
        if let patch = source.patchPath {
            guard FileManager.default.fileExists(atPath: patch) else { return "patch \(patch) is gone" }
            guard run(["-C", root.path, "apply", "--binary", "--whitespace=nowarn", patch]) else { return "the patch does not apply on \(sha.prefix(12))" }
        }
        return nil
    }

    struct ShardProblem: Error, CustomStringConvertible { var description: String }

    /// Lists the tests the job selects (cached per build and filter set), groups them by `Target/Class` and deals
    /// the classes into at most `n` groups, heaviest first onto the lightest group, weighted by recorded durations.
    func planShards(_ n: Int, xctestrun: URL, destination: String, filters: [String], dd: URL, stampURL: URL, log: URL) -> Result<[[String]], ShardProblem> {
        let stampKey = readStamp(stampURL)?.key ?? "none"
        let cache = dd.appendingPathComponent("tests-\(sha256(([stampKey] + filters).joined(separator: "\n")).prefix(16)).json")
        if !FileManager.default.fileExists(atPath: cache.path) {
            let tmp = cache.appendingPathExtension("tmp")
            let r = runner.run(config.xcodebuild, ["test-without-building", "-xctestrun", xctestrun.path,
                                                   "-destination", destination,
                                                   "-enumerate-tests", "-test-enumeration-style", "flat",
                                                   "-test-enumeration-format", "json", "-test-enumeration-output-path", tmp.path] + filters,
                               log: log, timeout: 600, idleTimeout: 300)
            guard r.status == 0, rename(tmp.path, cache.path) == 0 else { return .failure(ShardProblem(description: "test enumeration failed (exit \(r.status))")) }
        }
        guard let data = try? Data(contentsOf: cache), let tests = try? TestEnumeration.parse(data) else {
            try? FileManager.default.removeItem(at: cache)
            return .failure(ShardProblem(description: "could not read the test list"))
        }
        let durations = (try? Data(contentsOf: dd.appendingPathComponent("durations.json")))
            .flatMap { try? JSONDecoder().decode([String: Double].self, from: $0) } ?? [:]
        return .success(ShardPlanner.plan(tests: tests, shards: n, durations: durations))
    }

    /// Per-class durations from a result bundle, merged into `file` (latest run wins).
    func recordDurations(_ bundle: URL, into file: URL) {
        let r = CommandRunner().run(config.xcrun, ["xcresulttool", "get", "test-results", "tests", "--path", bundle.path, "--compact"],
                                    capture: true, timeout: 120)
        guard r.status == 0, let start = r.output.firstIndex(of: "{"),
              let fresh = try? ShardPlanner.classDurations(fromTestResults: Data(r.output[start...].utf8)), !fresh.isEmpty else { return }
        var all = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: Double].self, from: $0) } ?? [:]
        all.merge(fresh) { $1 }
        if let data = try? JSONEncoder().encode(all) { try? atomicWrite(data, to: file) }
    }

    /// Exports what XCTest attached to failures (screenshots of failing UI tests). nil when there is nothing.
    private func exportFailureAttachments(_ bundle: URL, to dir: URL) -> [String: [String]]? {
        try? FileManager.default.removeItem(at: dir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let r = CommandRunner().run(config.xcrun, ["xcresulttool", "export", "attachments", "--path", bundle.path,
                                                   "--output-path", dir.path, "--only-failures"], capture: true, timeout: 300)
        guard r.status == 0, let data = try? Data(contentsOf: dir.appendingPathComponent("manifest.json")),
              let files = try? AttachmentManifest.parse(data, directory: dir), !files.isEmpty else {
            if r.status != 0 { Log.error("export attachments: exit \(r.status) \(r.output.prefix(200))") }
            return nil
        }
        return files
    }

    private func readSummary(_ bundle: URL) -> XCResultSummary? {
        guard FileManager.default.fileExists(atPath: bundle.path) else { return nil }
        let r = CommandRunner().run(config.xcrun, ["xcresulttool", "get", "test-results", "summary", "--path", bundle.path, "--compact"],
                                    capture: true, timeout: 120)
        guard r.status == 0 else { return nil }
        // xcrun may print warnings before the JSON.
        let text = r.output
        guard let start = text.firstIndex(of: "{") else { return nil }
        return try? XCResultSummary.parse(Data(text[start...].utf8))
    }
}

/// The worker daemon: claims jobs from the broker one at a time and runs them on its own simulator.
public final class Worker {
    public let index: Int
    public let paths: SimqPaths
    public let config: PoolConfig
    public let sims: SimulatorProvider
    public let link: BrokerLink
    public let runner: CommandRunner
    public private(set) var info: WorkerInfo
    private let state: URL
    private var executor: JobExecutor

    public init(index: Int, paths: SimqPaths, config: PoolConfig, sims: SimulatorProvider, link: BrokerLink) throws {
        self.index = index; self.paths = paths; self.config = config; self.sims = sims; self.link = link
        state = paths.worker(index)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        runner = CommandRunner(pidFile: state.appendingPathComponent("child.pid"))
        let host = ProcessInfo.processInfo.hostName.components(separatedBy: ".").first ?? "localhost"
        let version = shell(config.xcodebuild, ["-version"]).output
        let build = version.split(separator: "\n").first { $0.hasPrefix("Build version") }.map { String($0.dropFirst("Build version ".count)) } ?? "?"
        let (model, runtime, platform) = try sims.describe(index: index)
        let id = "\(host)/\(index)"
        info = WorkerInfo(id: id, capabilities: WorkerCapabilities(xcodeBuild: build, runtime: runtime, model: model, host: host, platform: platform),
                          simulator: sims.simulatorName(index: index))
        executor = JobExecutor(paths: paths, config: config, index: index, sims: sims, runner: runner, workerId: id, xcodeBuild: build)
    }

    private let currentLock = NSLock()
    private var currentJob: String?

    /// Hands the running job back to the broker (on shutdown), so it is re-queued now instead of after the lease.
    public func releaseCurrent(reason: String) {
        currentLock.lock(); let id = currentJob; currentLock.unlock()
        guard let id else { return }
        runner.cancel()
        var req = BrokerRequest(op: .release, id: id, worker: info, reason: reason)
        req.countAttempt = false
        _ = try? link.send(req)
    }

    private var pendingReportURL: URL { state.appendingPathComponent("pending-report.json") }

    private struct PendingReport: Codable { var jobId: String; var result: JobResult }

    /// Sends a finished result, retrying while the broker is down. Returns false if the broker refused it.
    @discardableResult
    func deliver(jobId: String, result: JobResult, retryFor: TimeInterval = 3600) -> Bool {
        try? atomicWrite(JSON.encoder.encode(PendingReport(jobId: jobId, result: result)), to: pendingReportURL)
        defer { try? FileManager.default.removeItem(at: pendingReportURL) }
        let deadline = Date().addingTimeInterval(retryFor)
        var delay: UInt32 = 1
        while true {
            do {
                let r = try link.send(BrokerRequest(op: .report, id: jobId, worker: info, result: result))
                if !r.ok { Log.error("broker refused result for \(jobId): \(r.error ?? "?")") }
                return r.ok
            } catch {
                if Date() > deadline { Log.error("giving up reporting \(jobId): \(error)"); return false }
                Log.error("report \(jobId): \(error); retrying in \(delay)s")
                sleep(delay)
                delay = min(delay * 2, 15)
            }
        }
    }

    /// Recovers from a previous crash: kills its leftover xcodebuild and re-sends an undelivered result.
    public func recover() {
        CommandRunner.killLeftover(pidFile: state.appendingPathComponent("child.pid"))
        if let data = try? Data(contentsOf: pendingReportURL), let p = try? JSON.decoder.decode(PendingReport.self, from: data) {
            Log.info("re-sending result for \(p.jobId) from before a restart")
            deliver(jobId: p.jobId, result: p.result, retryFor: 60)
        }
    }

    /// Claims and runs one job if there is one. Returns whether it ran a job.
    @discardableResult
    public func runOnce() throws -> Bool {
        let res = try link.send(BrokerRequest(op: .claim, worker: info))
        guard res.ok, let job = res.job else { return false }
        Log.info("claimed \(job.id) (\(job.request.build.scheme), attempt \(job.attempts))")
        runner.resetCancel()
        currentLock.lock(); currentJob = job.id; currentLock.unlock()
        defer { currentLock.lock(); currentJob = nil; currentLock.unlock() }

        let lock = NSLock()
        var phase = "claimed"
        var finished = false
        var lost = false
        let leaseTTL = Double(config.leaseSeconds)
        executor.onPhase = { p in lock.lock(); phase = p; lock.unlock() }
        let beat = Thread { [self] in
            while true {
                lock.lock(); let done = finished; let p = phase; lock.unlock()
                if done { return }
                var hb = BrokerRequest(op: .heartbeat, id: job.id, worker: info, phase: p)
                hb.idleSeconds = runner.lastOutputAt.map { Date().timeIntervalSince($0) }
                if let r = try? link.send(hb), r.ok {
                    switch r.heartbeat {
                    case .cancel?: runner.cancel()
                    case .lost?:
                        lock.lock(); lost = true; lock.unlock()
                        runner.cancel()
                        return
                    default: break
                    }
                }
                // Short sleeps so a finished job does not wait out a whole interval.
                let next = Date().addingTimeInterval(max(1, leaseTTL / 3))
                while Date() < next {
                    lock.lock(); let d = finished; lock.unlock()
                    if d { return }
                    usleep(200_000)
                }
            }
        }
        beat.start()
        let result = executor.execute(job)
        lock.lock(); finished = true; let wasLost = lost; lock.unlock()

        if wasLost {
            Log.error("lost the lease on \(job.id); dropping it (\(result.status.rawValue))")
            return true
        }
        if let groups = executor.pendingSplit {
            executor.pendingSplit = nil
            var req = BrokerRequest(op: .split, id: job.id, worker: info, result: result)
            req.groups = groups
            if let r = try? link.send(req), r.ok {
                Log.info("split \(job.id) into \(groups.count) shards")
            } else {
                Log.error("broker refused to split \(job.id); handing it back")
                _ = try? link.send(BrokerRequest(op: .release, id: job.id, worker: info, reason: "split refused"))
            }
            return true
        }
        Log.info("finished \(job.id): \(result.status.rawValue) — \(result.summary)")
        deliver(jobId: job.id, result: result)
        return true
    }

    public func run() -> Never {
        recover()
        // Boot the simulator up front, so the first job does not pay for it.
        do { _ = try sims.bootHealthy(index: index, startLevel: 0) } catch { Log.error("initial boot: \(error)") }
        var brokerDown = false
        while true {
            do {
                if try !runOnce() { usleep(500_000) }
                if brokerDown { Log.info("broker is back"); brokerDown = false }
            } catch {
                if !brokerDown { Log.error("broker unreachable: \(error)"); brokerDown = true }
                sleep(2)
            }
        }
    }
}
