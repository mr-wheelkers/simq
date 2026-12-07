import Foundation

public struct SimDevice: Sendable, Equatable {
    public var name: String
    public var udid: String
    public var state: String
    public var runtime: String
    public var deviceType: String?
    public var isBooted: Bool { state == "Booted" }
}

public struct SimRuntime: Sendable, Equatable {
    public var identifier: String
    public var version: String
    public var name: String
    /// "iOS", "watchOS", … as simctl reports it (older simctl: taken from the identifier).
    public var platform: String
    /// Device type identifiers this runtime can create; empty when simctl does not say.
    public var supportedDeviceTypes: [String]
    public init(identifier: String, version: String, name: String, platform: String? = nil, supportedDeviceTypes: [String] = []) {
        self.identifier = identifier; self.version = version; self.name = name
        self.platform = platform ?? (identifier.contains("watchOS") ? "watchOS" : identifier.contains("tvOS") ? "tvOS" : "iOS")
        self.supportedDeviceTypes = supportedDeviceTypes
    }
    public var isIOS: Bool { platform == "iOS" }
    /// The xcodebuild destination platform: "iOS Simulator", "watchOS Simulator".
    public var destinationPlatform: String { "\(platform) Simulator" }
    /// Whether a device of this type can be created on it.
    public func supports(deviceType: String) -> Bool {
        supportedDeviceTypes.isEmpty || supportedDeviceTypes.contains(deviceType)
    }
}

public enum SimError: Error, CustomStringConvertible {
    case notOwned(String)
    case failed(String)
    public var description: String {
        switch self {
        case .notOwned(let n): return "refusing to touch simulator \(n): simq only manages simulators named simq-*"
        case .failed(let m): return m
        }
    }
}

/// `xcrun simctl`, limited to simulators whose name starts with `simq-`: simq never boots, erases or deletes
/// anyone else's simulator.
public final class Simctl: @unchecked Sendable {
    public static let ownedPrefix = "simq-"
    public let xcrun: String

    public init(xcrun: String = "/usr/bin/xcrun") { self.xcrun = xcrun }

    private func simctl(_ args: [String], timeout: TimeInterval = 120) -> (status: Int32, output: String) {
        shell(xcrun, ["simctl"] + args, timeout: timeout)
    }

    private func json(_ args: [String]) throws -> [String: Any] {
        let r = simctl(args + ["-j"])
        guard r.status == 0, let obj = try JSONSerialization.jsonObject(with: Data(r.output.utf8)) as? [String: Any] else {
            throw SimError.failed("simctl \(args.joined(separator: " ")) failed: \(r.output.prefix(500))")
        }
        return obj
    }

    public func devices() throws -> [SimDevice] {
        let obj = try json(["list", "devices"])
        var out: [SimDevice] = []
        for (runtime, list) in obj["devices"] as? [String: [[String: Any]]] ?? [:] {
            for d in list {
                guard let name = d["name"] as? String, let udid = d["udid"] as? String else { continue }
                out.append(SimDevice(name: name, udid: udid, state: d["state"] as? String ?? "?", runtime: runtime,
                                     deviceType: d["deviceTypeIdentifier"] as? String))
            }
        }
        return out.sorted { $0.name < $1.name }
    }

    public func ownedDevices() throws -> [SimDevice] {
        try devices().filter { $0.name.hasPrefix(Self.ownedPrefix) }
    }

    public func runtimes() throws -> [SimRuntime] {
        let obj = try json(["list", "runtimes"])
        return (obj["runtimes"] as? [[String: Any]] ?? []).compactMap { r in
            guard r["isAvailable"] as? Bool ?? true, let id = r["identifier"] as? String,
                  let version = r["version"] as? String else { return nil }
            let types = (r["supportedDeviceTypes"] as? [[String: Any]] ?? []).compactMap { $0["identifier"] as? String }
            return SimRuntime(identifier: id, version: version, name: r["name"] as? String ?? id,
                              platform: r["platform"] as? String, supportedDeviceTypes: types)
        }
    }

    public func deviceTypeIdentifier(named name: String) throws -> String? {
        let obj = try json(["list", "devicetypes"])
        let types = obj["devicetypes"] as? [[String: Any]] ?? []
        return types.first { ($0["name"] as? String)?.caseInsensitiveCompare(name) == .orderedSame }?["identifier"] as? String
    }

    private func requireOwned(_ name: String) throws {
        guard name.hasPrefix(Self.ownedPrefix) else { throw SimError.notOwned(name) }
    }

    public func create(name: String, deviceType: String, runtime: String) throws -> String {
        try requireOwned(name)
        let r = simctl(["create", name, deviceType, runtime])
        guard r.status == 0, !r.output.isEmpty else { throw SimError.failed("simctl create \(name): \(r.output)") }
        return r.output.split(separator: "\n").last.map(String.init) ?? r.output
    }

    public func clone(_ device: SimDevice, as name: String) throws -> String {
        try requireOwned(device.name); try requireOwned(name)
        let r = simctl(["clone", device.udid, name])
        guard r.status == 0, !r.output.isEmpty else { throw SimError.failed("simctl clone \(device.name) \(name): \(r.output)") }
        return r.output.split(separator: "\n").last.map(String.init) ?? r.output
    }

    /// Boots (if needed) and waits until the simulator has finished booting.
    public func boot(_ device: SimDevice, timeout: TimeInterval = 240) throws {
        try requireOwned(device.name)
        if !device.isBooted {
            let r = simctl(["boot", device.udid], timeout: timeout)
            if r.status != 0 && !r.output.contains("current state: Booted") {
                throw SimError.failed("simctl boot \(device.name): \(r.output)")
            }
        }
        let s = simctl(["bootstatus", device.udid, "-b"], timeout: timeout)
        guard s.status == 0 else { throw SimError.failed("simctl bootstatus \(device.name): exit \(s.status) \(s.output.suffix(300))") }
    }

    public func shutdown(_ device: SimDevice) {
        guard device.name.hasPrefix(Self.ownedPrefix) else { return }
        _ = simctl(["shutdown", device.udid], timeout: 120)
    }

    public func erase(_ device: SimDevice) throws {
        try requireOwned(device.name)
        shutdown(device)
        let r = simctl(["erase", device.udid], timeout: 180)
        guard r.status == 0 else { throw SimError.failed("simctl erase \(device.name): \(r.output)") }
    }

    public func delete(_ device: SimDevice) throws {
        try requireOwned(device.name)
        shutdown(device)
        let r = simctl(["delete", device.udid], timeout: 180)
        guard r.status == 0 else { throw SimError.failed("simctl delete \(device.name): \(r.output)") }
    }
}

/// Pool settings, from `config.json` in simq's home.
public struct PoolConfig: Codable, Sendable, Equatable {
    public var workers: Int = 2
    public var model: String = "iPhone 17"
    /// iOS runtime version; nil = newest installed.
    public var runtime: String?
    /// Lease length; workers heartbeat every third of it.
    public var leaseSeconds: Int = 30
    /// Attempts per job before the broker gives up (lost workers, hung commands).
    public var maxAttempts: Int = 2
    /// Builds of different projects at the same time (each project is always one at a time).
    public var maxConcurrentBuilds: Int = 1
    /// Allows the last healing step: killing CoreSimulatorService, which also disturbs simulators simq does not own.
    public var allowSimulatorServiceRestart: Bool = false
    /// The broker's periodic cleanup: results/patches older than `pruneResultDays`, DerivedData unused for
    /// `pruneDerivedDays`, every `pruneIntervalHours` (0 = never).
    public var pruneResultDays: Int = 7
    public var pruneDerivedDays: Int = 14
    public var pruneIntervalHours: Int = 6
    /// `simq doctor` warns above this much disk in simq's home.
    public var diskWarnGB: Int = 60
    public var xcodebuild: String = "/usr/bin/xcodebuild"
    public var xcrun: String = "/usr/bin/xcrun"
    /// More pools beside the main one (`workers` × `model`), e.g. Apple Watch simulators. Their workers are
    /// numbered after the main pool's, and their simulators are named `simq-<pool>-N`.
    public var pools: [ExtraPool] = []

    public init() {}

    /// All workers, main pool and extra pools.
    public var totalWorkers: Int { max(1, workers) + pools.reduce(0) { $0 + max(0, $1.workers) } }

    /// Which pool worker `index` (1-based, over all pools) belongs to.
    public func slot(_ index: Int) -> PoolSlot {
        var start = max(1, workers)
        if index <= start { return PoolSlot(pool: nil, model: model, runtime: runtime, number: index) }
        for p in pools where p.workers > 0 {
            if index <= start + p.workers { return PoolSlot(pool: p.name, model: p.model, runtime: p.runtime, number: index - start) }
            start += p.workers
        }
        // Beyond the configured workers (a stale agent): treat as the main pool.
        return PoolSlot(pool: nil, model: model, runtime: runtime, number: index)
    }

    /// Every pool slot, in worker order.
    public var slots: [(index: Int, slot: PoolSlot)] { (1...totalWorkers).map { ($0, slot($0)) } }

    public static func load(_ paths: SimqPaths) -> PoolConfig {
        guard let data = try? Data(contentsOf: paths.config) else { return PoolConfig() }
        do { return try JSON.decoder.decode(PoolConfig.self, from: data) } catch {
            Log.error("could not read \(paths.config.path): \(error); using defaults")
            return PoolConfig()
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = PoolConfig()
        workers = try c.decodeIfPresent(Int.self, forKey: .workers) ?? d.workers
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? d.model
        runtime = try c.decodeIfPresent(String.self, forKey: .runtime)
        leaseSeconds = try c.decodeIfPresent(Int.self, forKey: .leaseSeconds) ?? d.leaseSeconds
        maxAttempts = try c.decodeIfPresent(Int.self, forKey: .maxAttempts) ?? d.maxAttempts
        maxConcurrentBuilds = try c.decodeIfPresent(Int.self, forKey: .maxConcurrentBuilds) ?? d.maxConcurrentBuilds
        allowSimulatorServiceRestart = try c.decodeIfPresent(Bool.self, forKey: .allowSimulatorServiceRestart) ?? d.allowSimulatorServiceRestart
        pruneResultDays = try c.decodeIfPresent(Int.self, forKey: .pruneResultDays) ?? d.pruneResultDays
        pruneDerivedDays = try c.decodeIfPresent(Int.self, forKey: .pruneDerivedDays) ?? d.pruneDerivedDays
        pruneIntervalHours = try c.decodeIfPresent(Int.self, forKey: .pruneIntervalHours) ?? d.pruneIntervalHours
        diskWarnGB = try c.decodeIfPresent(Int.self, forKey: .diskWarnGB) ?? d.diskWarnGB
        xcodebuild = try c.decodeIfPresent(String.self, forKey: .xcodebuild) ?? d.xcodebuild
        xcrun = try c.decodeIfPresent(String.self, forKey: .xcrun) ?? d.xcrun
        pools = try c.decodeIfPresent([ExtraPool].self, forKey: .pools) ?? d.pools
    }
}

/// A pool beside the main one: `workers` simulators of `model`.
public struct ExtraPool: Codable, Sendable, Equatable {
    /// Short name, used in simulator names (`simq-<name>-N`): letters, digits and dashes.
    public var name: String
    public var model: String
    /// Runtime version; nil = newest installed that can run `model`.
    public var runtime: String?
    public var workers: Int
    public init(name: String, model: String, runtime: String? = nil, workers: Int = 1) {
        self.name = name; self.model = model; self.runtime = runtime; self.workers = workers
    }
}

/// One worker's place: its pool, model, runtime and number within the pool.
public struct PoolSlot: Sendable, Equatable {
    /// nil = the main pool.
    public var pool: String?
    public var model: String
    public var runtime: String?
    public var number: Int
    public var prefix: String { pool.map { "simq-\($0)-" } ?? "simq-" }
    public var simulatorName: String { "\(prefix)\(number)" }
    public var goldenName: String { "\(prefix)golden" }
}

/// The golden simulator and the per-worker clones made from it.
public final class SimPool: @unchecked Sendable {
    public let simctl: Simctl
    public let config: PoolConfig
    /// Serialises creating and cloning across worker processes (two workers starting together would both create
    /// a golden device).
    public let lockFile: URL?
    public static let goldenName = "simq-golden"

    public init(simctl: Simctl, config: PoolConfig, lockFile: URL? = nil) {
        self.simctl = simctl
        self.config = config
        self.lockFile = lockFile
    }

    private func withPoolLock<T>(_ body: () throws -> T) throws -> T {
        guard let lockFile else { return try body() }
        let lock = FileLock(lockFile)
        try lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    /// The simulator of worker `index` in the main pool; `config.slot(index).simulatorName` covers every pool.
    public static func workerName(_ index: Int) -> String { "simq-\(index)" }

    /// The newest installed runtime that can create `model` (or the configured version), for the main pool.
    public func resolveRuntime() throws -> SimRuntime { try resolveRuntime(config.slot(1)) }

    private var runtimeCache: [String: SimRuntime] = [:]
    private let cacheLock = NSLock()

    /// The runtime for a pool slot: the configured version, or the newest installed one, that supports its model.
    /// A runtime made for one device only (`iOS-27-2-iPhone19-4`) is passed over for any other model.
    public func resolveRuntime(_ slot: PoolSlot) throws -> SimRuntime {
        let cacheKey = "\(slot.model)|\(slot.runtime ?? "")"
        cacheLock.lock(); let cached = runtimeCache[cacheKey]; cacheLock.unlock()
        if let cached { return cached }
        guard let type = try simctl.deviceTypeIdentifier(named: slot.model) else {
            throw SimError.failed("unknown device model \(slot.model)")
        }
        let usable = try simctl.runtimes().filter { $0.supports(deviceType: type) }
        let r: SimRuntime
        if let wanted = slot.runtime {
            guard let found = usable.first(where: { $0.version == wanted || $0.version.hasPrefix(wanted + ".") }) else {
                throw SimError.failed("no runtime \(wanted) for \(slot.model) is installed (have: \(usable.map { "\($0.platform) \($0.version)" }.joined(separator: ", ")))")
            }
            r = found
        } else {
            guard let newest = usable.max(by: { $0.version.compare($1.version, options: .numeric) == .orderedAscending }) else {
                throw SimError.failed("no installed simulator runtime can run \(slot.model)")
            }
            r = newest
        }
        cacheLock.lock(); runtimeCache[cacheKey] = r; cacheLock.unlock()
        return r
    }

    /// The golden device of a pool: created once; workers clone it.
    /// Booted once and shut down before anything is cloned from it: a new device's first boot runs a data
    /// migration that can take minutes, and clones of a migrated golden skip it.
    public func golden(_ slot: PoolSlot) throws -> SimDevice {
        let runtime = try resolveRuntime(slot)
        let name = slot.goldenName
        var g = try simctl.devices().first(where: { $0.name == name && $0.runtime == runtime.identifier })
        if g == nil {
            guard let type = try simctl.deviceTypeIdentifier(named: slot.model) else {
                throw SimError.failed("unknown device model \(slot.model)")
            }
            let udid = try simctl.create(name: name, deviceType: type, runtime: runtime.identifier)
            Log.info("created \(name) \(slot.model) \(runtime.platform) \(runtime.version) (\(udid))")
            g = try simctl.devices().first(where: { $0.udid == udid })
        }
        guard var golden = g else { throw SimError.failed("created golden not listed") }
        let marker = lockFile?.deletingLastPathComponent().appendingPathComponent("golden-\(golden.udid).warm")
        if let marker, !FileManager.default.fileExists(atPath: marker.path) {
            Log.info("first boot of \(name) (data migration; can take minutes)")
            let start = Date()
            try simctl.boot(golden, timeout: 1200)
            simctl.shutdown(golden)
            try? Data().write(to: marker)
            Log.info("\(name) warmed in \(formatDuration(Date().timeIntervalSince(start)))")
            golden = try simctl.devices().first(where: { $0.udid == golden.udid }) ?? golden
        }
        return golden
    }

    public func device(for index: Int) throws -> SimDevice? {
        let slot = config.slot(index)
        let runtime = try resolveRuntime(slot)
        return try simctl.devices().first { $0.name == slot.simulatorName && $0.runtime == runtime.identifier }
    }

    /// The worker's simulator, cloned from golden if missing.
    public func ensureDevice(for index: Int) throws -> SimDevice {
        if let d = try device(for: index) { return d }
        return try withPoolLock {
            if let d = try device(for: index) { return d }
            return try cloneLocked(index)
        }
    }

    private func cloneLocked(_ index: Int) throws -> SimDevice {
        let slot = config.slot(index)
        let g = try golden(slot)
        let udid = try simctl.clone(g, as: slot.simulatorName)
        Log.info("cloned \(slot.simulatorName) from \(slot.goldenName) (\(udid))")
        guard let d = try simctl.devices().first(where: { $0.udid == udid }) else { throw SimError.failed("clone not listed") }
        return d
    }

    /// Boots the worker's simulator, healing step by step: reboot, erase, re-clone from golden, and (only when
    /// allowed) restart CoreSimulatorService. Returns the booted device and what it had to do.
    public func bootHealthy(index: Int, startLevel: Int = 0) throws -> (SimDevice, [String]) {
        var notes: [String] = []
        let maxLevel = config.allowSimulatorServiceRestart ? 4 : 3
        var lastError: Error?
        for level in startLevel...maxLevel {
            do {
                switch level {
                case 0: break
                case 1:
                    notes.append("rebooted simulator")
                    if let d = try device(for: index) { simctl.shutdown(d) }
                case 2:
                    notes.append("erased simulator")
                    if let d = try device(for: index) { try simctl.erase(d) }
                case 3:
                    notes.append("re-cloned simulator from golden")
                    if let d = try device(for: index) { try simctl.delete(d) }
                default:
                    notes.append("restarted CoreSimulatorService")
                    shell("/usr/bin/killall", ["-9", "com.apple.CoreSimulator.CoreSimulatorService"])
                    sleep(5)
                }
                let d = try ensureDevice(for: index)
                try simctl.boot(d, timeout: level == 0 ? 600 : 300)
                guard let booted = try device(for: index), booted.isBooted else { throw SimError.failed("not booted after boot") }
                return (booted, notes)
            } catch {
                Log.error("simulator \(config.slot(index).simulatorName) level \(level): \(error)")
                lastError = error
            }
        }
        throw lastError ?? SimError.failed("could not boot simulator")
    }
}
