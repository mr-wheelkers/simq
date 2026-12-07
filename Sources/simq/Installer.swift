import Darwin
import Foundation
import SimqCore

/// launchd agents: `dev.simq.broker` and `dev.simq.worker.<n>`, KeepAlive, logs in simq's home.
struct Installer {
    let paths: SimqPaths
    static let brokerLabel = "dev.simq.broker"
    static func workerLabel(_ n: Int) -> String { "dev.simq.worker.\(n)" }

    var agentsDir: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents") }
    var domain: String { "gui/\(getuid())" }

    func plistURL(_ label: String) -> URL { agentsDir.appendingPathComponent("\(label).plist") }

    func installedWorkerLabels() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: agentsDir.path)) ?? [])
            .filter { $0.hasPrefix("dev.simq.worker.") && $0.hasSuffix(".plist") }
            .map { String($0.dropLast(".plist".count)) }.sorted()
    }

    func plist(label: String, args: [String], binary: String) -> Data {
        var env: [String: String] = [
            // launchd's PATH is minimal; generate hooks (xcodegen, …) need the user's.
            "PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin",
            "SIMQ_HOME": paths.root.path,
        ]
        if let s = ProcessInfo.processInfo.environment["SIMQ_SOCKET"] { env["SIMQ_SOCKET"] = s }
        if let d = ProcessInfo.processInfo.environment["DEVELOPER_DIR"] { env["DEVELOPER_DIR"] = d }
        let dict: [String: Any] = [
            "Label": label,
            "ProgramArguments": [binary] + args,
            "RunAtLoad": true,
            "KeepAlive": true,
            "ThrottleInterval": 5,
            "ProcessType": "Interactive",
            "EnvironmentVariables": env,
            "StandardOutPath": paths.logs.appendingPathComponent("\(label).log").path,
            "StandardErrorPath": paths.logs.appendingPathComponent("\(label).log").path,
        ]
        return try! PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
    }

    @discardableResult
    func launchctl(_ args: [String]) -> (status: Int32, output: String) { shell("/bin/launchctl", args) }

    func bootout(_ label: String) {
        launchctl(["bootout", "\(domain)/\(label)"])
        // bootout returns before the process is gone.
        for _ in 0..<50 where launchctl(["print", "\(domain)/\(label)"]).status == 0 { usleep(100_000) }
    }

    /// `NAME:MODEL[:N]` adds or changes pool NAME (N workers, default 1); `NAME:0` removes it.
    static func applyPool(_ spec: String, to config: inout PoolConfig) throws {
        var parts = spec.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard let name = parts.first, !name.isEmpty,
              name.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == "-" }) else {
            throw UsageError("--pool NAME:MODEL[:N]: NAME is letters, digits and dashes (got \(spec))")
        }
        parts.removeFirst()
        if parts == ["0"] { config.pools.removeAll { $0.name == name }; return }
        var workers = 1
        if parts.count >= 2, let n = Int(parts.last!) { workers = max(0, n); parts.removeLast() }
        let model = parts.joined(separator: ":")
        guard !model.isEmpty else { throw UsageError("--pool \(spec): no model") }
        config.pools.removeAll { $0.name == name }
        if workers > 0 { config.pools.append(ExtraPool(name: name, model: model, workers: workers)) }
    }

    func install(_ argv: [String]) throws -> Int32 {
        let a = try Args(argv, flags: ["no-agents"])
        try paths.ensureDirectories()
        var config = PoolConfig.load(paths)
        if let n = try a.int("workers") { config.workers = max(1, n) }
        if let m = a.value("model") { config.model = m }
        if let r = a.value("runtime") { config.runtime = r }
        for spec in a.list("pool") { try Self.applyPool(spec, to: &config) }
        try atomicWrite(JSON.encoder.encode(config), to: paths.config)
        print("config: \(paths.config.path) (\(config.workers) worker(s), \(config.model), runtime \(config.runtime ?? "newest"))")
        for p in config.pools {
            print("  pool \(p.name): \(p.workers) worker(s), \(p.model), runtime \(p.runtime ?? "newest")")
        }

        // Copy this binary into simq's home, so the agents do not depend on a build directory.
        guard let me = Bundle.main.executableURL?.resolvingSymlinksInPath() else { throw UsageError("cannot find own executable") }
        let binary = paths.bin.appendingPathComponent("simq")
        if me.path != binary.path {
            let tmp = paths.bin.appendingPathComponent(".simq.new")
            try? FileManager.default.removeItem(at: tmp)
            try FileManager.default.copyItem(at: me, to: tmp)
            guard rename(tmp.path, binary.path) == 0 else { throw UsageError("could not install \(binary.path)") }
        }
        print("binary: \(binary.path)")

        let link = a.value("link").map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin")
        try? FileManager.default.createDirectory(at: link, withIntermediateDirectories: true)
        let linkPath = link.appendingPathComponent("simq")
        try? FileManager.default.removeItem(at: linkPath)
        if (try? FileManager.default.createSymbolicLink(at: linkPath, withDestinationURL: binary)) != nil {
            let onPath = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").contains { $0 == link.path }
            print("link: \(linkPath.path)\(onPath ? "" : "  (not on PATH: add \(link.path) to PATH)")")
        }

        if a.has("no-agents") { return 0 }
        try FileManager.default.createDirectory(at: agentsDir, withIntermediateDirectories: true)
        // Replace every agent: stale workers beyond the new count go away.
        for label in [Self.brokerLabel] + installedWorkerLabels() {
            bootout(label)
            try? FileManager.default.removeItem(at: plistURL(label))
        }
        var agents = [(Self.brokerLabel, ["broker"])]
        for n in 1...config.totalWorkers { agents.append((Self.workerLabel(n), ["worker", "\(n)"])) }
        for (label, args) in agents {
            try plist(label: label, args: args, binary: binary.path).write(to: plistURL(label))
            let r = launchctl(["bootstrap", domain, plistURL(label).path])
            print("agent \(label): \(r.status == 0 ? "started" : "bootstrap failed: \(r.output)")")
        }
        // Give the broker a moment, then report.
        for _ in 0..<30 {
            if (try? BrokerClient(paths: paths, timeout: 2).send(BrokerRequest(op: .ping)))?.ok == true { break }
            usleep(200_000)
        }
        print("")
        return try Doctor(paths: paths).run([])
    }

    func uninstall(_ argv: [String]) throws -> Int32 {
        let a = try Args(argv, flags: ["delete-simulators", "purge"])
        for label in [Self.brokerLabel] + installedWorkerLabels() {
            bootout(label)
            try? FileManager.default.removeItem(at: plistURL(label))
            print("removed agent \(label)")
        }
        let link = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/simq")
        if let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: link.path), dest.hasPrefix(paths.root.path) {
            try? FileManager.default.removeItem(at: link)
            print("removed \(link.path)")
        }
        if a.has("delete-simulators") || a.has("purge") {
            let config = PoolConfig.load(paths)
            let simctl = Simctl(xcrun: config.xcrun)
            for d in try simctl.ownedDevices() {
                try simctl.delete(d)
                print("deleted simulator \(d.name) (\(d.udid))")
            }
        }
        if a.has("purge") {
            try? FileManager.default.removeItem(at: paths.root)
            print("removed \(paths.root.path)")
        }
        return 0
    }

    func showConfig(_ argv: [String]) throws -> Int32 {
        print(String(decoding: try JSON.encoder.encode(PoolConfig.load(paths)), as: UTF8.self))
        return 0
    }
}

struct Doctor {
    let paths: SimqPaths

    func run(_ argv: [String]) throws -> Int32 {
        let a = try Args(argv, flags: ["fix"])
        var problems = 0
        func ok(_ s: String) { print("  ok    \(s)") }
        func bad(_ s: String) { print("  FAIL  \(s)"); problems += 1 }
        func warn(_ s: String) { print("  warn  \(s)") }

        let config = PoolConfig.load(paths)
        print("simq \(simqVersion) — home \(paths.root.path)")
        print("toolchain:")
        let xv = shell(config.xcodebuild, ["-version"])
        if xv.status == 0 { ok(xv.output.replacingOccurrences(of: "\n", with: ", ")) } else { bad("xcodebuild: \(xv.output)") }
        let xr = shell(config.xcrun, ["xcresulttool", "version"])
        if xr.status == 0 { ok("xcresulttool \(xr.output.prefix(60))") } else { bad("xcresulttool: \(xr.output.prefix(200))") }

        print("simulators:")
        let simctl = Simctl(xcrun: config.xcrun)
        let pool = SimPool(simctl: simctl, config: config, lockFile: paths.workers.appendingPathComponent("simulators.lock"))
        let owned = (try? simctl.ownedDevices()) ?? []
        // Every simulator a pool uses, as name → runtime identifier: what is not in it is unused.
        var expected: [String: String] = [:]
        let byPool = Dictionary(grouping: config.slots, by: { $0.slot.pool ?? "" })
        for key in byPool.keys.sorted() {
            let slots = byPool[key]!.sorted { $0.index < $1.index }
            let first = slots[0].slot
            let label = first.pool.map { "pool \($0)" } ?? "main pool"
            let runtime: SimRuntime
            do {
                runtime = try pool.resolveRuntime(first)
                ok("\(label): \(first.model), \(runtime.platform) \(runtime.version) (\(first.runtime == nil ? "newest installed" : "configured")), \(slots.count) worker(s)")
            } catch { bad("\(label): \(error)"); continue }
            expected[first.goldenName] = runtime.identifier
            for (n, slot) in slots {
                let name = slot.simulatorName
                expected[name] = runtime.identifier
                if let d = owned.first(where: { $0.name == name && $0.runtime == runtime.identifier }) {
                    ok("\(name) \(d.state) (\(d.udid))")
                } else if a.has("fix") {
                    do { let d = try pool.ensureDevice(for: n); ok("\(name) created (\(d.udid))") } catch { bad("\(name): \(error)") }
                } else {
                    warn("\(name) missing (its worker creates it on start; or `simq doctor --fix`)")
                }
            }
        }
        let others = owned.filter { expected[$0.name] != $0.runtime }
        for d in others { warn("unused simq simulator \(d.name) (\(d.udid)) — `simq uninstall --delete-simulators` removes all") }

        print("daemons:")
        let inst = Installer(paths: paths)
        let labels = [Installer.brokerLabel] + inst.installedWorkerLabels()
        for label in labels {
            let p = shell("/bin/launchctl", ["print", "\(inst.domain)/\(label)"])
            if p.status != 0 {
                if FileManager.default.fileExists(atPath: inst.plistURL(label).path) {
                    if a.has("fix") {
                        let r = shell("/bin/launchctl", ["bootstrap", inst.domain, inst.plistURL(label).path])
                        r.status == 0 ? ok("\(label) bootstrapped") : bad("\(label) not loaded: \(r.output)")
                    } else { bad("\(label) installed but not loaded (`simq doctor --fix`)") }
                } else if label == Installer.brokerLabel {
                    warn("launchd agents not installed (`simq install`)")
                }
                continue
            }
            let state = p.output.split(separator: "\n").first { $0.contains("state = ") }?.trimmingCharacters(in: .whitespaces) ?? "?"
            let pid = p.output.split(separator: "\n").first { $0.trimmingCharacters(in: .whitespaces).hasPrefix("pid = ") }?.trimmingCharacters(in: .whitespaces)
            state.contains("running") ? ok("\(label) \(state)\(pid.map { ", \($0)" } ?? "")") : bad("\(label) \(state)")
        }
        do {
            let r = try BrokerClient(paths: paths, timeout: 3).send(BrokerRequest(op: .list, limit: 0))
            ok("broker answers on \(paths.socket.path)")
            let workers = r.workers ?? []
            let fresh = workers.filter { Date().timeIntervalSince($0.lastSeen) < 60 }
            if fresh.isEmpty { bad("no worker has checked in during the last minute") } else { ok("\(fresh.count) worker(s) checked in: \(fresh.map(\.id).joined(separator: ", "))") }
            let queued = (r.jobs ?? []).filter { $0.state == .queued }.count
            let running = (r.jobs ?? []).filter { $0.state == .running }.count
            ok("queue: \(running) running, \(queued) waiting")
        } catch {
            bad("broker not reachable: \(error)")
        }

        print("disk:")
        let gb = { (b: Int64) in String(format: "%.1f GB", Double(b) / 1e9) }
        var total: Int64 = 0
        for (name, dir) in [("DerivedData", paths.derived), ("results", paths.artifacts), ("checkouts", paths.root.appendingPathComponent("checkouts"))] {
            let used = diskUsage(dir)
            total += used
            ok("\(name): \(gb(used))")
        }
        let limit = Int64(config.diskWarnGB) * 1_000_000_000
        if total > limit { warn("simq uses \(gb(total)), over diskWarnGB (\(config.diskWarnGB) GB): `simq prune`, or lower pruneDerivedDays") }
        ok(config.pruneIntervalHours > 0 ? "broker prunes every \(config.pruneIntervalHours)h (results \(config.pruneResultDays)d, DerivedData \(config.pruneDerivedDays)d)" : "automatic prune off")
        print(problems == 0 ? "all good" : "\(problems) problem(s)")
        return problems == 0 ? 0 : 1
    }
}
