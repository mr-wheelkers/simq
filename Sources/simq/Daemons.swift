import Foundation
import SimqCore

enum Daemons {
    static func broker(paths: SimqPaths) throws -> Int32 {
        Log.prefix = "simq-broker"
        let config = PoolConfig.load(paths)
        let core = BrokerCore(store: try JobStore(paths: paths), leaseTTL: TimeInterval(config.leaseSeconds),
                              maxAttempts: max(1, config.maxAttempts))
        let server = SocketServer(path: paths.socket.path) { core.handle($0) }
        try server.start()
        Log.info("listening on \(paths.socket.path) (home \(paths.root.path), lease \(config.leaseSeconds)s)")
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                Log.info("stopping")
                server.stop()
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }
        let reaper = DispatchSource.makeTimerSource(queue: .global())
        reaper.schedule(deadline: .now() + 2, repeating: 2)
        reaper.setEventHandler {
            for id in core.reap() { Log.info("lease expired: \(id)") }
        }
        reaper.resume()
        signalSources.append(reaper)
        if config.pruneIntervalHours > 0 {
            let pruner = DispatchSource.makeTimerSource(queue: .global())
            let every = Double(config.pruneIntervalHours) * 3600
            pruner.schedule(deadline: .now() + 60, repeating: every)
            pruner.setEventHandler {
                let r = core.sweep(resultAge: Double(config.pruneResultDays) * 86400, derivedAge: Double(config.pruneDerivedDays) * 86400)
                if !r.jobs.isEmpty || !r.derived.isEmpty || r.patches > 0 {
                    Log.info("prune: \(r.jobs.count) result(s), \(r.derived.count) DerivedData dir(s), \(r.patches) patch(es)")
                }
            }
            pruner.resume()
            signalSources.append(pruner)
        }
        dispatchMain()
    }

    nonisolated(unsafe) static var signalSources: [DispatchSourceProtocol] = []

    static func worker(paths: SimqPaths, _ argv: [String]) throws -> Int32 {
        guard let n = argv.first.flatMap(Int.init), n >= 1 else { throw UsageError("usage: simq worker N (N ≥ 1)") }
        Log.prefix = "simq-worker.\(n)"
        try paths.ensureDirectories()
        let config = PoolConfig.load(paths)
        let sims: SimulatorProvider
        if ProcessInfo.processInfo.environment["SIMQ_FAKE_SIMULATORS"] == "1" {
            sims = FakeSimulators(config: config)
        } else {
            sims = SimPool(simctl: Simctl(xcrun: config.xcrun), config: config, lockFile: paths.workers.appendingPathComponent("simulators.lock"))
        }
        let worker = try Worker(index: n, paths: paths, config: config, sims: sims, link: BrokerClient(paths: paths))
        Log.info("worker \(worker.info.id): \(worker.info.capabilities.model) \(worker.info.capabilities.platform ?? "iOS") \(worker.info.capabilities.runtime), Xcode \(worker.info.capabilities.xcodeBuild)")
        // On SIGTERM: stop the running xcodebuild and leave; the lease expires and the job is re-queued.
        signal(SIGTERM, SIG_IGN)
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        term.setEventHandler {
            Log.info("stopping")
            worker.releaseCurrent(reason: "worker stopped")
            exit(0)
        }
        term.resume()
        signalSources.append(term)
        worker.run()
    }
}
