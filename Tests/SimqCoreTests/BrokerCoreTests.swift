import XCTest
@testable import SimqCore

final class Clock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    func advance(_ s: TimeInterval) { now = now.addingTimeInterval(s) }
}

func tempDir(_ name: String = "simq") -> URL {
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("\(name)-\(UUID().uuidString.prefix(8))")
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func request(_ scheme: String = "App", priority: Int = 0, device: DeviceSpec = DeviceSpec()) -> JobRequest {
    JobRequest(source: SourceRef(path: "/src", fingerprint: "fp", dirty: false),
               build: BuildSpec(workdir: "/src", scheme: scheme), device: device, priority: priority)
}

let caps = WorkerCapabilities(xcodeBuild: "X", runtime: "26.5", model: "iPhone 17", host: "h")
func worker(_ id: String) -> WorkerInfo { WorkerInfo(id: id, capabilities: caps) }

final class BrokerCoreTests: XCTestCase {
    var paths: SimqPaths!
    var clock: Clock!
    var core: BrokerCore!

    override func setUp() {
        paths = SimqPaths(root: tempDir())
        clock = Clock()
        core = makeCore()
    }

    func makeCore() -> BrokerCore {
        let c = clock!
        return BrokerCore(store: try! JobStore(paths: paths), leaseTTL: 30, maxAttempts: 3, now: { c.now })
    }

    func testFIFOWithinPriority() {
        let a = core.submit(request("A"))
        let b = core.submit(request("B"))
        let urgent = core.submit(request("U", priority: 5))
        XCTAssertEqual(core.position(of: urgent.id), 0)
        XCTAssertEqual(core.claim(worker: worker("w1"))?.id, urgent.id)
        XCTAssertEqual(core.claim(worker: worker("w2"))?.id, a.id)
        XCTAssertEqual(core.claim(worker: worker("w3"))?.id, b.id)
        XCTAssertNil(core.claim(worker: worker("w4")))
    }

    func testClaimMatchesCapabilities() {
        let wrong = core.submit(request("iPad", device: DeviceSpec(model: "iPad Pro")))
        let right = core.submit(request("Phone", device: DeviceSpec(model: "iphone 17", runtime: "26.5")))
        XCTAssertEqual(core.claim(worker: worker("w1"))?.id, right.id)
        XCTAssertNil(core.claim(worker: worker("w2")))
        XCTAssertEqual(core.get(wrong.id)?.state, .queued)
    }

    func testReportOnlyFromLeaseHolder() {
        let job = core.submit(request())
        _ = core.claim(worker: worker("w1"))
        XCTAssertFalse(core.report(jobId: job.id, workerId: "w2", result: JobResult(status: .passed, summary: "")))
        XCTAssertTrue(core.report(jobId: job.id, workerId: "w1", result: JobResult(status: .passed, summary: "ok")))
        XCTAssertEqual(core.get(job.id)?.state, .done)
        XCTAssertEqual(core.get(job.id)?.result?.status, .passed)
        XCTAssertFalse(core.report(jobId: job.id, workerId: "w1", result: JobResult(status: .failed, summary: "late")))
    }

    func testExpiredLeaseRequeuesThenGivesUp() {
        let job = core.submit(request())
        for attempt in 1...3 {
            XCTAssertEqual(core.claim(worker: worker("w\(attempt)"))?.attempts, attempt)
            clock.advance(10)
            XCTAssertEqual(core.heartbeat(jobId: job.id, workerId: "w\(attempt)", phase: "testing"), .ok)
            clock.advance(29)
            XCTAssertEqual(core.reap(), [])
            clock.advance(2)
            XCTAssertEqual(core.reap(), [job.id])
            // The worker that lost its lease hears about it and its late report is ignored.
            XCTAssertEqual(core.heartbeat(jobId: job.id, workerId: "w\(attempt)", phase: "testing"), .lost)
        }
        let final = core.get(job.id)!
        XCTAssertEqual(final.state, .done)
        XCTAssertEqual(final.result?.status, .error)
    }

    func testDefaultGivesUpAfterTwoAttempts() {
        let c = clock!
        let twice = BrokerCore(store: try! JobStore(paths: SimqPaths(root: tempDir())), leaseTTL: 30, now: { c.now })
        let job = twice.submit(request())
        for attempt in 1...2 {
            XCTAssertEqual(twice.claim(worker: worker("w\(attempt)"))?.attempts, attempt)
            clock.advance(31)
            XCTAssertEqual(twice.reap(), [job.id])
        }
        XCTAssertEqual(twice.get(job.id)?.result?.status, .error)
    }

    func testSilentCommandIsTakenBackAfterItsIdleLimit() {
        var req = request()
        req.idleTimeout = 60
        let job = core.submit(req)
        XCTAssertEqual(core.claim(worker: worker("w1"))?.id, job.id)
        // Busy but quiet for less than limit + grace: left alone, and the lease shows the silence.
        XCTAssertEqual(core.heartbeat(jobId: job.id, workerId: "w1", phase: "testing", idleSeconds: 300), .ok)
        XCTAssertEqual(core.reap(), [])
        XCTAssertNotNil(core.get(job.id)?.lease?.lastOutputAt)
        // Quiet for longer: the heartbeat goes on, but the job is taken back and the worker told so.
        XCTAssertEqual(core.heartbeat(jobId: job.id, workerId: "w1", phase: "testing", idleSeconds: 60 + BrokerCore.idleGrace + 1), .ok)
        XCTAssertEqual(core.reap(), [job.id])
        XCTAssertEqual(core.get(job.id)?.state, .queued)
        XCTAssertTrue(core.get(job.id)!.events.last!.what.contains("no output"))
        XCTAssertEqual(core.heartbeat(jobId: job.id, workerId: "w1", phase: "testing"), .lost)
        // No command running (lock wait, boot): never counted as silence.
        XCTAssertEqual(core.claim(worker: worker("w2"))?.id, job.id)
        XCTAssertEqual(core.heartbeat(jobId: job.id, workerId: "w2", phase: "waiting for build lock", idleSeconds: nil), .ok)
        clock.advance(20)
        XCTAssertEqual(core.reap(), [])
    }

    func testIdleLimitDefaults() {
        var r = request()
        r.testTimeout = 600
        XCTAssertEqual(r.idleLimit, 900)
        r.testTimeout = 1200
        XCTAssertEqual(r.idleLimit, 1500, "room for one test running to its XCTest allowance")
        r.idleTimeout = 120
        XCTAssertEqual(r.idleLimit, 120)
        r.idleTimeout = 0
        XCTAssertNil(r.idleLimit)
    }

    func testCancelQueuedAndRunning() {
        let queued = core.submit(request("Q"))
        let running = core.submit(request("R", priority: 1))
        XCTAssertEqual(core.claim(worker: worker("w1"))?.id, running.id)
        XCTAssertEqual(core.cancel(queued.id)?.result?.status, .cancelled)
        XCTAssertNil(core.claim(worker: worker("w2")))
        XCTAssertEqual(core.cancel(running.id)?.state, .running)
        XCTAssertEqual(core.heartbeat(jobId: running.id, workerId: "w1", phase: "testing"), .cancel)
        // A cancelled job whose worker dies is finished as cancelled, not retried.
        clock.advance(31)
        XCTAssertEqual(core.reap(), [running.id])
        XCTAssertEqual(core.get(running.id)?.result?.status, .cancelled)
    }

    func testBrokerRestartKeepsQueueAndGivesRunningJobsAGracePeriod() {
        let a = core.submit(request("A"))
        let b = core.submit(request("B"))
        _ = core.claim(worker: worker("w1"))
        clock.advance(25)
        core = makeCore()  // a new broker over the same disk queue
        XCTAssertEqual(core.get(a.id)?.state, .running)
        XCTAssertEqual(core.position(of: b.id), 0)
        clock.advance(25)
        XCTAssertEqual(core.reap(), [], "grace period restarts with the broker")
        XCTAssertEqual(core.heartbeat(jobId: a.id, workerId: "w1", phase: "testing"), .ok)
        clock.advance(31)
        XCTAssertEqual(core.reap(), [a.id])
        XCTAssertEqual(core.claim(worker: worker("w2"))?.id, a.id, "the re-queued job keeps its place (seq)")
        let c = core.submit(request("C"))
        XCTAssertGreaterThan(core.get(c.id)!.seq, core.get(b.id)!.seq)
    }

    func testReleaseRequeuesImmediately() {
        let job = core.submit(request())
        _ = core.claim(worker: worker("w1"))
        XCTAssertTrue(core.release(jobId: job.id, workerId: "w1", reason: "stopping"))
        XCTAssertEqual(core.get(job.id)?.state, .queued)
        XCTAssertEqual(core.claim(worker: worker("w2"))?.attempts, 2)
    }

    func testStoreResolvesDuplicateAfterCrash() throws {
        let job = core.submit(request())
        _ = core.claim(worker: worker("w1"))
        // Simulate a crash between writing running/ and removing incoming/.
        var stale = core.get(job.id)!
        stale.state = .queued
        try JSON.encoder.encode(stale).write(to: paths.incoming.appendingPathComponent("\(job.id).json"))
        core = makeCore()
        XCTAssertEqual(core.get(job.id)?.state, .running)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.incoming.appendingPathComponent("\(job.id).json").path))
    }

    func testPrune() {
        let job = core.submit(request())
        _ = core.claim(worker: worker("w1"))
        core.report(jobId: job.id, workerId: "w1", result: JobResult(status: .passed, summary: ""))
        let keep = core.submit(request())
        clock.advance(8 * 86400)
        XCTAssertEqual(core.prune(olderThan: 7 * 86400), [job.id])
        XCTAssertNil(core.get(job.id))
        XCTAssertNotNil(core.get(keep.id))
    }

    func testSplitRunsShardsFirstAndFoldsTheirResults() {
        var req = request("Big")
        req.shards = 2
        let parent = core.submit(req)
        let other = core.submit(request("Other"))
        _ = core.claim(worker: worker("w1"))
        var partial = JobResult(status: .passed, summary: "split")
        partial.timings.build = 300
        let children = core.split(jobId: parent.id, workerId: "w1", groups: [["T/A"], ["T/B", "T/C"]], partial: partial)!
        XCTAssertEqual(children.map(\.request.only), [["T/A"], ["T/B", "T/C"]])
        XCTAssertEqual(core.reap(), [], "a split parent has no lease to expire")
        clock.advance(100)
        XCTAssertEqual(core.reap(), [])
        // Shards go ahead of work queued before them.
        XCTAssertEqual(core.claim(worker: worker("w1"))?.id, children[0].id)
        XCTAssertEqual(core.claim(worker: worker("w2"))?.id, children[1].id)
        XCTAssertEqual(core.get(other.id)?.state, .queued)

        var ok = JobResult(status: .passed, summary: "3 passed", passed: 3)
        ok.timings.test = 40
        core.report(jobId: children[0].id, workerId: "w1", result: ok)
        XCTAssertEqual(core.get(parent.id)?.state, .running, "waits for every shard")
        var bad = JobResult(status: .failed, summary: "1 failed", passed: 1, failed: 1,
                            failures: [TestFailure(test: "T/B/x()", target: "T", message: "boom")])
        bad.timings.test = 60
        core.report(jobId: children[1].id, workerId: "w2", result: bad)
        let done = core.get(parent.id)!
        XCTAssertEqual(done.state, .done)
        XCTAssertEqual(done.result?.status, .failed)
        XCTAssertEqual(done.result?.passed, 4)
        XCTAssertEqual(done.result?.failures.map(\.test), ["T/B/x()"])
        XCTAssertEqual(done.result?.timings.build, 300)
        XCTAssertEqual(done.result?.timings.test, 60, "shards run side by side")
        XCTAssertTrue(done.result!.summary.contains("2 shards"), done.result!.summary)
    }

    func testCancellingAShardedJobCancelsItsShards() {
        var req = request("Big")
        req.shards = 3
        let parent = core.submit(req)
        _ = core.claim(worker: worker("w1"))
        let children = core.split(jobId: parent.id, workerId: "w1", groups: [["A"], ["B"], ["C"]],
                                  partial: JobResult(status: .passed, summary: ""))!
        XCTAssertEqual(core.claim(worker: worker("w2"))?.id, children[0].id)
        _ = core.cancel(parent.id)
        XCTAssertEqual(core.get(children[1].id)?.result?.status, .cancelled)
        XCTAssertEqual(core.heartbeat(jobId: children[0].id, workerId: "w2", phase: "testing"), .cancel)
        core.report(jobId: children[0].id, workerId: "w2", result: JobResult(status: .cancelled, summary: "cancelled"))
        XCTAssertEqual(core.get(parent.id)?.result?.status, .cancelled)
    }

    func testShardThatGivesUpFailsTheParentAsError() {
        var req = request("Big")
        req.shards = 2
        let parent = core.submit(req)
        _ = core.claim(worker: worker("w1"))
        let children = core.split(jobId: parent.id, workerId: "w1", groups: [["A"], ["B"]], partial: JobResult(status: .passed, summary: ""))!
        _ = core.claim(worker: worker("w1"))
        core.report(jobId: children[0].id, workerId: "w1", result: JobResult(status: .passed, summary: "", passed: 2))
        for n in 1...3 {
            XCTAssertEqual(core.claim(worker: worker("d\(n)"))?.id, children[1].id)
            clock.advance(31)
            core.reap()
        }
        let p = core.get(parent.id)!
        XCTAssertEqual(p.result?.status, .error)
        XCTAssertTrue(p.result!.summary.contains("shard 2: error"), p.result!.summary)
    }

    func testShutdownReleaseDoesNotUseUpAttempts() {
        let job = core.submit(request())
        for n in 1...5 {
            XCTAssertEqual(core.claim(worker: worker("w\(n)"))?.attempts, 1)
            XCTAssertTrue(core.release(jobId: job.id, workerId: "w\(n)", reason: "worker stopped", countAttempt: false))
            XCTAssertEqual(core.get(job.id)?.state, .queued, "restart \(n) re-queues instead of giving up")
        }
        var req = BrokerRequest(op: .release, id: job.id, worker: worker("w9"), reason: "stopping")
        req.countAttempt = false
        _ = core.claim(worker: worker("w9"))
        XCTAssertTrue(core.handle(req).ok)
        XCTAssertEqual(core.get(job.id)?.attempts, 0)
    }

    func testSweepKeepsWhatIsStillNeeded() throws {
        let fm = FileManager.default
        let patches = paths.root.appendingPathComponent("patches")
        try fm.createDirectory(at: patches, withIntermediateDirectories: true)
        let old = Date().addingTimeInterval(-30 * 86400)
        func file(_ url: URL) throws { try Data("x".utf8).write(to: url); try fm.setAttributes([.modificationDate: old], ofItemAtPath: url.path) }
        let needed = patches.appendingPathComponent("needed.patch"), stale = patches.appendingPathComponent("stale.patch")
        try file(needed); try file(stale)
        var req = request()
        req.source.patchPath = needed.path
        _ = core.submit(req)  // queued: its patch must survive

        let unused = paths.derived.appendingPathComponent("Old-1"), busy = paths.derived.appendingPathComponent("Busy-2")
        for d in [unused, busy] {
            try fm.createDirectory(at: d, withIntermediateDirectories: true)
            try file(d.appendingPathComponent("simq-stamp.json"))
        }
        let held = FileLock(busy.appendingPathComponent("build.lock"))
        try held.lock(shared: true)  // a worker is testing from it
        defer { held.unlock() }

        let dry = core.sweep(resultAge: 7 * 86400, derivedAge: 14 * 86400, dryRun: true)
        XCTAssertEqual(dry.derived, ["Old-1"])
        XCTAssertTrue(fm.fileExists(atPath: unused.path), "dry run removes nothing")

        let r = core.sweep(resultAge: 7 * 86400, derivedAge: 14 * 86400)
        XCTAssertEqual(r.derived, ["Old-1"])
        XCTAssertEqual(r.patches, 1)
        XCTAssertFalse(fm.fileExists(atPath: unused.path))
        XCTAssertTrue(fm.fileExists(atPath: busy.path))
        XCTAssertTrue(fm.fileExists(atPath: needed.path))
        XCTAssertFalse(fm.fileExists(atPath: stale.path))
    }

    func testProtocolRoundTripOverSocket() throws {
        let server = SocketServer(path: paths.root.appendingPathComponent("s.sock").path) { [core] in core!.handle($0) }
        try server.start()
        defer { server.stop() }
        let client = BrokerClient(socketPath: server.path)
        XCTAssertEqual(try client.send(BrokerRequest(op: .ping)).version, simqVersion)
        let sub = try client.send(BrokerRequest(op: .submit, job: request("Sock")))
        XCTAssertEqual(sub.position, 0)
        let got = try client.send(BrokerRequest(op: .get, id: String(sub.job!.id.suffix(4))))
        XCTAssertEqual(got.job?.id, sub.job?.id)
        var future = BrokerRequest(op: .ping)
        future.schema = simqSchemaVersion + 1
        XCTAssertFalse(try client.send(future).ok)
    }
}
