import XCTest
@testable import SimqCore

/// The real `simq` binary as broker, workers and client, with the fake xcodebuild and no simulators.
final class DaemonTests: XCTestCase {
    var home: URL!
    var state: URL!
    var project: URL!
    var procs: [String: Process] = [:]
    var simq: URL!
    var env: [String: String] = [:]

    override func setUpWithError() throws {
        simq = Bundle(for: DaemonTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("simq")
        guard FileManager.default.isExecutableFile(atPath: simq.path) else { throw XCTSkip("simq binary not built at \(simq.path)") }
        home = tempDir("d")
        state = tempDir("st")
        project = tempDir("p")
        try "a".write(to: project.appendingPathComponent("A.swift"), atomically: true, encoding: .utf8)
        try "project = \"Fake.xcodeproj\"\nscheme = \"Fake\"\ntest_timeout = 60\n"
            .write(to: project.appendingPathComponent(".simq.toml"), atomically: true, encoding: .utf8)
        let shims = Bundle.module.url(forResource: "Shims", withExtension: nil)!
        for tool in ["xcodebuild", "xcrun"] { chmod(shims.appendingPathComponent(tool).path, 0o755) }
        var config = PoolConfig()
        config.xcodebuild = shims.appendingPathComponent("xcodebuild").path
        config.xcrun = shims.appendingPathComponent("xcrun").path
        config.leaseSeconds = 3
        config.workers = 2
        try JSON.encoder.encode(config).write(to: home.appendingPathComponent("config.json"))
        env = ["SIMQ_HOME": home.path, "FAKE_STATE": state.path, "SIMQ_FAKE_SIMULATORS": "1"]
    }

    override func tearDown() {
        for p in procs.values where p.isRunning { kill(p.processIdentifier, SIGKILL); p.waitUntilExit() }
        // Fake test runs left behind by a SIGKILLed worker.
        for n in 1...2 { CommandRunner.killLeftover(pidFile: SimqPaths(root: home).worker(n).appendingPathComponent("child.pid")) }
    }

    @discardableResult
    func start(_ name: String, _ args: [String]) throws -> Process {
        let p = Process()
        p.executableURL = simq
        p.arguments = args
        p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 }
        let log = home.appendingPathComponent("\(name).log")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let h = try FileHandle(forWritingTo: log)
        h.seekToEndOfFile()
        p.standardOutput = h
        p.standardError = h
        try p.run()
        procs[name] = p
        return p
    }

    func client(_ args: [String]) throws -> (status: Int32, out: String) {
        let p = Process()
        p.executableURL = simq
        p.arguments = args
        p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 }
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    func waitForBroker() throws {
        let c = BrokerClient(socketPath: home.appendingPathComponent("broker.sock").path, timeout: 2)
        for _ in 0..<50 {
            if (try? c.send(BrokerRequest(op: .ping)))?.ok == true { return }
            usleep(100_000)
        }
        XCTFail("broker did not come up: \((try? String(contentsOf: home.appendingPathComponent("broker.log"), encoding: .utf8)) ?? "")")
    }

    func job(_ id: String) throws -> Job {
        let c = BrokerClient(socketPath: home.appendingPathComponent("broker.sock").path, timeout: 5)
        return try c.send(BrokerRequest(op: .get, id: id)).job!
    }

    func waitUntil(_ timeout: TimeInterval, _ what: String, _ cond: () throws -> Bool) rethrows {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try cond() { return }
            usleep(200_000)
        }
        XCTFail("timed out waiting for \(what)")
    }

    func set(_ name: String, _ value: String) { try! value.write(to: state.appendingPathComponent(name), atomically: true, encoding: .utf8) }
    func lines(_ name: String) -> [String] {
        ((try? String(contentsOf: state.appendingPathComponent(name), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    func testConcurrentSubmitsRunFIFOWithoutClashes() throws {
        try start("broker", ["broker"]); try waitForBroker()
        set("test-seconds", "1")
        // Queue first, then start one worker: the order it runs them in is the queue order.
        var ids: [String] = []
        for _ in 0..<4 {
            let r = try client(["submit", project.path, "--quiet"])
            XCTAssertEqual(r.status, 0)
            ids.append(r.out.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        try start("worker1", ["worker", "1"])
        try waitUntil(60, "all jobs") { try ids.allSatisfy { try job($0).state == .done } }
        let started = try ids.map { try job($0).startedAt! }
        XCTAssertEqual(started, started.sorted(), "FIFO")
        for id in ids { XCTAssertEqual(try job(id).result?.status, .passed) }

        // Two workers, two concurrent `submit --wait` clients: both pass, each on its own simulator.
        try start("worker2", ["worker", "2"])
        let group = DispatchGroup()
        var codes: [Int32] = []
        let lock = NSLock()
        for _ in 0..<2 {
            group.enter()
            DispatchQueue.global().async {
                let r = try? self.client(["submit", self.project.path, "--wait", "--quiet"])
                lock.lock(); codes.append(r?.status ?? -1); lock.unlock()
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 60), .success)
        XCTAssertEqual(codes, [0, 0])
        XCTAssertEqual(lines("clashes").count, 0)
        XCTAssertEqual(lines("builds").count, 1, "one build, every later run reuses it")
    }

    func testSubmitWaitExitCodes() throws {
        try start("broker", ["broker"]); try waitForBroker()
        try start("worker1", ["worker", "1"])
        set("test-mode", "fail")
        let r = try client(["submit", project.path, "--wait"])
        XCTAssertEqual(r.status, 1)
        XCTAssertTrue(r.out.contains("FAILED"), r.out)
        XCTAssertTrue(r.out.contains("FakeTests/testBad()"), r.out)
        set("build-fail", "")
        sleep(1); try "b".write(to: project.appendingPathComponent("A.swift"), atomically: true, encoding: .utf8)
        XCTAssertEqual(try client(["submit", project.path, "--wait"]).status, 2)
        let json = try client(["status", "--json"])
        XCTAssertEqual(json.status, 0)
        XCTAssertTrue(json.out.contains("\"workers\""))
    }

    func testWaitHandsBackAfterMaxWaitAndTheJobKeepsRunning() throws {
        try start("broker", ["broker"]); try waitForBroker()
        try start("worker1", ["worker", "1"])
        set("test-seconds", "6")
        let start = Date()
        let r = try client(["submit", project.path, "--wait", "--max-wait", "2"])
        XCTAssertEqual(r.status, 6, r.out)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        let id = String(r.out.split(separator: " ").first ?? "")
        XCTAssertNotEqual(try job(id).state, .done)
        XCTAssertEqual(try client(["wait", id, "--max-wait", "60"]).status, 0, "waiting again picks up the result")
    }

    func testShardedSubmitWaitReportsTheFailingShard() throws {
        try start("broker", ["broker"]); try waitForBroker()
        try start("worker1", ["worker", "1"])
        try start("worker2", ["worker", "2"])
        set("fail-class", "FakeTests/B")
        let r = try client(["submit", project.path, "--shards", "2", "--wait"])
        XCTAssertEqual(r.status, 1, r.out)
        XCTAssertTrue(r.out.contains("in 2 shards"), r.out)
        XCTAssertTrue(r.out.contains("FakeTests/testBad()"), r.out)
        XCTAssertEqual(lines("clashes").count, 0)
    }

    func testKilledWorkerJobIsRequeuedAndFinishes() throws {
        try start("broker", ["broker"]); try waitForBroker()
        set("test-seconds", "4")
        let w1 = try start("worker1", ["worker", "1"])
        let id = try client(["submit", project.path, "--quiet"]).out.trimmingCharacters(in: .whitespacesAndNewlines)
        try waitUntil(20, "testing phase") { try job(id).lease?.phase == "testing" }
        kill(w1.processIdentifier, SIGKILL)
        w1.waitUntilExit()
        set("test-seconds", "0")
        try start("worker2", ["worker", "2"])
        try waitUntil(30, "re-queued job to finish") { try job(id).state == .done }
        let j = try job(id)
        XCTAssertEqual(j.result?.status, .passed)
        XCTAssertEqual(j.attempts, 2)
        XCTAssertTrue(j.events.contains { $0.what.contains("expired") }, "\(j.events)")
    }

    func testKilledBrokerDoesNotLoseTheJob() throws {
        let broker = try start("broker", ["broker"]); try waitForBroker()
        set("test-seconds", "5")
        try start("worker1", ["worker", "1"])
        let id = try client(["submit", project.path, "--quiet"]).out.trimmingCharacters(in: .whitespacesAndNewlines)
        try waitUntil(20, "testing phase") { try job(id).lease?.phase == "testing" }
        // The client waits through the outage.
        var waitStatus: Int32 = -1
        let waited = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            waitStatus = (try? self.client(["wait", id, "--quiet"]))?.status ?? -2
            waited.signal()
        }
        kill(broker.processIdentifier, SIGKILL)
        broker.waitUntilExit()
        sleep(2)
        try start("broker2", ["broker"]); try waitForBroker()
        XCTAssertEqual(waited.wait(timeout: .now() + 40), .success)
        XCTAssertEqual(waitStatus, 0)
        let j = try job(id)
        XCTAssertEqual(j.result?.status, .passed)
        XCTAssertEqual(j.attempts, 1, "the same run finished; nothing was re-run")
    }
}
