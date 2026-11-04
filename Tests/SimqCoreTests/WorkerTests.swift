import XCTest
@testable import SimqCore

/// The worker pipeline against the fake xcodebuild shim, in-process.
final class WorkerTests: XCTestCase {
    var paths: SimqPaths!
    var state: URL!
    var project: URL!
    var core: BrokerCore!
    var config = PoolConfig()

    override func setUp() {
        paths = SimqPaths(root: tempDir("home"))
        state = tempDir("state")
        project = tempDir("proj")
        try! "a".write(to: project.appendingPathComponent("A.swift"), atomically: true, encoding: .utf8)
        setenv("FAKE_STATE", state.path, 1)
        let shims = Bundle.module.url(forResource: "Shims", withExtension: nil)!
        for tool in ["xcodebuild", "xcrun"] { chmod(shims.appendingPathComponent(tool).path, 0o755) }
        config.xcodebuild = shims.appendingPathComponent("xcodebuild").path
        config.xcrun = shims.appendingPathComponent("xcrun").path
        config.leaseSeconds = 3
        core = BrokerCore(store: try! JobStore(paths: paths), leaseTTL: 3)
    }

    func makeWorker(_ n: Int = 1) throws -> Worker {
        try Worker(index: n, paths: paths, config: config, sims: FakeSimulators(), link: DirectLink(core))
    }

    func submit(only: [String] = [], kind: TestKind = .all, timeout: Int = 60, idleTimeout: Int? = nil) -> Job {
        let src = Fingerprint.compute(dir: project.path)
        var req = JobRequest(source: SourceRef(path: project.path, fingerprint: src.fingerprint, dirty: false),
                             build: BuildSpec(workdir: project.path, project: "Fake.xcodeproj", scheme: "Fake"),
                             kind: kind, only: only, timeout: timeout)
        req.testTimeout = 60
        req.idleTimeout = idleTimeout
        return core.submit(req)
    }

    func lines(_ name: String) -> [String] {
        ((try? String(contentsOf: state.appendingPathComponent(name), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    func set(_ name: String, _ value: String) { try! value.write(to: state.appendingPathComponent(name), atomically: true, encoding: .utf8) }

    func testPassThenSkipBuildThenRebuildAfterChange() throws {
        let w = try makeWorker()
        let first = submit()
        XCTAssertTrue(try w.runOnce())
        var r = core.get(first.id)!.result!
        XCTAssertEqual(r.status, .passed, r.summary)
        XCTAssertEqual(r.passed, 4)
        XCTAssertFalse(r.buildSkipped)
        XCTAssertEqual(lines("builds").count, 1)
        XCTAssertTrue(lines("tests")[0].contains("-parallel-testing-enabled NO"))
        XCTAssertTrue(lines("tests")[0].contains("-default-test-execution-time-allowance 60"))

        let second = submit(kind: .unit)
        XCTAssertTrue(try w.runOnce())
        r = core.get(second.id)!.result!
        XCTAssertTrue(r.buildSkipped, "unchanged source skips build-for-testing")
        XCTAssertEqual(lines("builds").count, 1)
        XCTAssertTrue(lines("tests")[1].contains("-only-testing:FakeTests"))
        XCTAssertFalse(lines("tests")[1].contains("FakeUITests"))

        sleep(1)  // the walk fingerprint uses mtimes
        try "changed".write(to: project.appendingPathComponent("A.swift"), atomically: true, encoding: .utf8)
        let third = submit()
        XCTAssertTrue(try w.runOnce())
        r = core.get(third.id)!.result!
        XCTAssertFalse(r.buildSkipped)
        XCTAssertFalse(r.sourceDrift)
        XCTAssertEqual(lines("builds").count, 2)

        // Edited after submitting: rebuilt, and the result says it is for the newer tree.
        let fourth = submit()
        sleep(1)
        try "again".write(to: project.appendingPathComponent("A.swift"), atomically: true, encoding: .utf8)
        XCTAssertTrue(try w.runOnce())
        r = core.get(fourth.id)!.result!
        XCTAssertFalse(r.buildSkipped)
        XCTAssertTrue(r.sourceDrift, "the tree changed after submit")
        XCTAssertEqual(lines("builds").count, 3)
    }

    func testFailingTestsAndBuildFailure() throws {
        let w = try makeWorker()
        set("test-mode", "fail")
        let failing = submit()
        try w.runOnce()
        let r = core.get(failing.id)!.result!
        XCTAssertEqual(r.status, .failed)
        XCTAssertEqual(r.failures.first?.test, "FakeTests/testBad()")
        let shot = try XCTUnwrap(r.failures.first?.attachments?.first)
        XCTAssertTrue(shot.hasSuffix("attachments/testBad_1.png"), shot)
        XCTAssertTrue(FileManager.default.fileExists(atPath: shot))
        XCTAssertEqual(r.status.exitCode, 1)

        set("build-fail", "")
        sleep(1)
        try "b".write(to: project.appendingPathComponent("A.swift"), atomically: true, encoding: .utf8)
        let broken = submit()
        try w.runOnce()
        let b = core.get(broken.id)!.result!
        XCTAssertEqual(b.status, .buildFailed)
        XCTAssertEqual(b.buildErrors, ["/src/App.swift:3:1: error: fake build error"])
    }

    func testHangingRunTimesOutAndMarksSimulatorForHealing() throws {
        let w = try makeWorker()
        set("test-mode", "hang")
        let job = submit(timeout: 2)
        let start = Date()
        try w.runOnce()
        XCTAssertLessThan(Date().timeIntervalSince(start), 15)
        XCTAssertEqual(core.get(job.id)!.result!.status, .timeout)
    }

    func testSilentRunIsKilledByTheIdleWatchdogLongBeforeItsTimeout() throws {
        let w = try makeWorker()
        set("test-mode", "hang")
        let job = submit(timeout: 600, idleTimeout: 2)
        let start = Date()
        try w.runOnce()
        XCTAssertLessThan(Date().timeIntervalSince(start), 15)
        let r = core.get(job.id)!.result!
        XCTAssertEqual(r.status, .timeout)
        XCTAssertTrue(r.summary.contains("printed nothing"), r.summary)
    }

    func testRunWithoutResultsIsRetriedOnceThenError() throws {
        let w = try makeWorker()
        set("test-mode", "noresult")
        let job = submit()
        try w.runOnce()
        let r = core.get(job.id)!.result!
        XCTAssertEqual(r.status, .error)
        XCTAssertEqual(lines("tests").count, 2, "one retry after healing the simulator")
        XCTAssertTrue(r.summary.contains("fake heal"), r.summary)
    }

    func testCancelDuringTests() throws {
        let w = try makeWorker()
        set("test-seconds", "20")
        let job = submit()
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) { _ = self.core.cancel(job.id) }
        let start = Date()
        try w.runOnce()
        XCTAssertLessThan(Date().timeIntervalSince(start), 15)
        XCTAssertEqual(core.get(job.id)!.result!.status, .cancelled)
    }

    func testTwoWorkersShareOneBuild() throws {
        set("build-seconds", "2")
        let w1 = try makeWorker(1), w2 = try makeWorker(2)
        let a = submit(), b = submit()
        let group = DispatchGroup()
        for w in [w1, w2] {
            group.enter()
            DispatchQueue.global().async { _ = try? w.runOnce(); group.leave() }
        }
        group.wait()
        XCTAssertEqual(core.get(a.id)?.result?.status, .passed)
        XCTAssertEqual(core.get(b.id)?.result?.status, .passed)
        XCTAssertEqual(lines("builds").count, 1, "the second worker waits for the build lock and reuses the products")
        XCTAssertEqual(lines("clashes").count, 0)
        XCTAssertTrue([a, b].contains { core.get($0.id)!.result!.buildSkipped })
    }

    func testSnapshotSharesOneBuildAcrossWorktrees() throws {
        let repo = tempDir("repo")
        let git = { (dir: URL, args: [String]) in XCTAssertEqual(shell("/usr/bin/git", ["-C", dir.path] + args).status, 0, args.joined(separator: " ")) }
        git(repo, ["init", "-q"]); git(repo, ["config", "user.email", "t@t"]); git(repo, ["config", "user.name", "t"])
        let ios = repo.appendingPathComponent("ios")
        try FileManager.default.createDirectory(at: ios, withIntermediateDirectories: true)
        try "a".write(to: ios.appendingPathComponent("A.swift"), atomically: true, encoding: .utf8)
        try "Fake.xcodeproj/\n".write(to: repo.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        git(repo, ["add", "."]); git(repo, ["commit", "-qm", "one"])
        let wt1 = tempDir("wt1"), wt2 = tempDir("wt2")
        try FileManager.default.removeItem(at: wt1); try FileManager.default.removeItem(at: wt2)
        git(repo, ["worktree", "add", "-q", "--detach", wt1.path])
        git(repo, ["worktree", "add", "-q", "--detach", wt2.path])

        func snapshotJob(_ tree: URL) -> Job {
            let dir = tree.appendingPathComponent("ios")
            let src = Fingerprint.compute(dir: dir.path)
            var source = SourceRef(path: src.gitRoot!, repo: src.repo, sha: src.sha, fingerprint: src.fingerprint, dirty: src.dirty)
            if let patch = Fingerprint.fullPatch(root: src.gitRoot!) {
                let f = tempDir("patch").appendingPathComponent("p.patch")
                try! patch.write(to: f)
                source.patchPath = f.path
            }
            var req = JobRequest(source: source, build: BuildSpec(workdir: dir.path, project: "Fake.xcodeproj", scheme: "Fake"))
            req.snapshot = true
            return core.submit(req)
        }

        let w = try makeWorker()
        let a = snapshotJob(wt1)
        try w.runOnce()
        XCTAssertEqual(core.get(a.id)?.result?.status, .passed, core.get(a.id)?.result?.summary ?? "")
        let b = snapshotJob(wt2)
        try w.runOnce()
        XCTAssertEqual(core.get(b.id)?.result?.buildSkipped, true, "same sha from another worktree reuses the build")
        XCTAssertEqual(lines("builds").count, 1)

        // Dirty and untracked files travel in the patch; the checkout matches the worktree, not HEAD.
        try "edited".write(to: wt2.appendingPathComponent("ios/A.swift"), atomically: true, encoding: .utf8)
        try "new".write(to: wt2.appendingPathComponent("ios/New.swift"), atomically: true, encoding: .utf8)
        let c = snapshotJob(wt2)
        try w.runOnce()
        let checkout = URL(fileURLWithPath: core.get(c.id)!.result!.artifacts["checkout"]!)
        XCTAssertEqual(try String(contentsOf: checkout.appendingPathComponent("ios/A.swift"), encoding: .utf8), "edited")
        XCTAssertEqual(try String(contentsOf: checkout.appendingPathComponent("ios/New.swift"), encoding: .utf8), "new")
        XCTAssertEqual(core.get(c.id)?.result?.buildSkipped, false)

        // Back to the clean sha: the untracked file is gone again and the tree is HEAD's.
        let d = snapshotJob(wt1)
        try w.runOnce()
        XCTAssertEqual(core.get(d.id)?.result?.status, .passed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkout.appendingPathComponent("ios/New.swift").path))
        XCTAssertEqual(try String(contentsOf: checkout.appendingPathComponent("ios/A.swift"), encoding: .utf8), "a")
        XCTAssertEqual(shell("/usr/bin/git", ["-C", repo.path, "status", "--porcelain"]).output, "", "the user's repo is untouched")
    }

    func testShardedJobSplitsRunsOnBothWorkersAndRecordsDurations() throws {
        set("test-seconds", "1")
        let w1 = try makeWorker(1), w2 = try makeWorker(2)
        var job = submit()
        var req = job.request
        req.shards = 2
        job = core.submit(req)
        _ = core.cancel(core.list().first { $0.request.shards == nil && $0.state == .queued }!.id)  // drop the plain one

        XCTAssertTrue(try w1.runOnce(), "w1 builds, lists tests and splits")
        let parent = core.get(job.id)!
        XCTAssertEqual(parent.children?.count, 2)
        XCTAssertEqual(lines("enumerations").count, 1)
        set("test-seconds", "4")  // long enough that running the shards one after the other would show
        let group = DispatchGroup()
        for w in [w1, w2] {
            group.enter()
            DispatchQueue.global().async { _ = try? w.runOnce(); group.leave() }
        }
        group.wait()
        let done = core.get(job.id)!
        XCTAssertEqual(done.state, .done)
        XCTAssertEqual(done.result?.status, .passed, done.result?.summary ?? "")
        XCTAssertEqual(done.result?.passed, 8, "4 per shard from the fake")
        XCTAssertEqual(lines("builds").count, 1, "the shards reuse the parent's build")
        XCTAssertEqual(Set(done.result!.worker!.components(separatedBy: ", ")).count, 2, "both workers ran a shard")
        let tests = lines("tests")
        XCTAssertEqual(tests.count, 2)
        let starts = tests.compactMap { Int($0.split(separator: " ")[0]) }
        XCTAssertLessThanOrEqual(abs(starts[0] - starts[1]), 1, "the two shards test side by side, not one after the other")
        XCTAssertTrue(tests.allSatisfy { $0.contains("-only-testing:FakeTests/") || $0.contains("-only-testing:FakeUITests/") })

        // Durations were recorded (fake: A = 30s, B = 2s) and the next split puts A alone; the test list is cached.
        let dd = paths.derived.appendingPathComponent(JobExecutor.derivedKey(job.request.build))
        let durations = try JSONDecoder().decode([String: Double].self, from: Data(contentsOf: dd.appendingPathComponent("durations.json")))
        XCTAssertEqual(durations["FakeTests/A"], 30)
        let again = core.submit(req)
        try w1.runOnce()
        let shards = core.get(again.id)!.children!.compactMap { core.get($0)?.request.only }
        XCTAssertTrue(shards.contains(["FakeTests/A"]), "\(shards)")
        XCTAssertEqual(lines("enumerations").count, 1, "test list cached for an unchanged build")
    }

    func testRebuildDoesNotWaitForARunningTest() throws {
        let w1 = try makeWorker(1), w2 = try makeWorker(2)
        _ = submit()
        try w1.runOnce()  // warm build
        set("test-seconds", "6")
        let long = submit()
        let started = DispatchSemaphore(value: 0)
        DispatchQueue.global().async { started.signal(); _ = try? w1.runOnce() }
        started.wait()
        sleep(2)  // w1 is testing from its clone of the products
        try "changed".write(to: project.appendingPathComponent("A.swift"), atomically: true, encoding: .utf8)
        set("test-seconds", "0")
        let changed = submit()
        let t0 = Date()
        try w2.runOnce()
        XCTAssertLessThan(Date().timeIntervalSince(t0), 4, "the rebuild ran while the long test was still going")
        XCTAssertEqual(core.get(changed.id)?.result?.status, .passed)
        XCTAssertEqual(lines("builds").count, 2)
        for _ in 0..<40 where core.get(long.id)?.state != .done { usleep(250_000) }
        XCTAssertEqual(core.get(long.id)?.result?.status, .passed, "the long run kept its own products")
    }

    func testSnapshotJobsWithDifferentBuildKeysDoNotShareACheckoutMidBuild() throws {
        let repo = tempDir("race")
        let git = { (dir: URL, args: [String]) in XCTAssertEqual(shell("/usr/bin/git", ["-C", dir.path] + args).status, 0, args.joined(separator: " ")) }
        git(repo, ["init", "-q"]); git(repo, ["config", "user.email", "t@t"]); git(repo, ["config", "user.name", "t"])
        let ios = repo.appendingPathComponent("ios")
        try FileManager.default.createDirectory(at: ios, withIntermediateDirectories: true)
        try "one".write(to: ios.appendingPathComponent("A.swift"), atomically: true, encoding: .utf8)
        git(repo, ["add", "."]); git(repo, ["commit", "-qm", "one"])
        try "two".write(to: ios.appendingPathComponent("A.swift"), atomically: true, encoding: .utf8)
        git(repo, ["commit", "-qam", "two"])
        let wt = tempDir("race-wt"); try FileManager.default.removeItem(at: wt)
        git(repo, ["worktree", "add", "-q", "--detach", wt.path, "HEAD~1"])

        func job(_ tree: URL, project: String?) -> Job {
            let dir = tree.appendingPathComponent("ios")
            let src = Fingerprint.compute(dir: dir.path)
            var req = JobRequest(source: SourceRef(path: src.gitRoot!, repo: src.repo, sha: src.sha, fingerprint: src.fingerprint, dirty: false),
                                 build: BuildSpec(workdir: dir.path, project: project, scheme: "Fake"))
            req.snapshot = true
            return core.submit(req)
        }
        set("build-seconds", "3")
        // Different specs → different DerivedData (and project locks), same repository → same checkout.
        let a = job(repo, project: "Fake.xcodeproj"), b = job(wt, project: nil)
        let w1 = try makeWorker(1), w2 = try makeWorker(2)
        let group = DispatchGroup()
        for w in [w1, w2] {
            group.enter()
            DispatchQueue.global().async { _ = try? w.runOnce(); group.leave() }
        }
        group.wait()
        XCTAssertEqual(lines("builds").count, 2)
        XCTAssertEqual(lines("source-changed-during-build"), [], "a build's sources changed under it")
        XCTAssertEqual(core.get(a.id)?.result?.status, .passed)
        XCTAssertEqual(core.get(b.id)?.result?.status, .passed)
    }
}
