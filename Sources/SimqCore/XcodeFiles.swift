import Foundation

/// The test targets an `.xctestrun` file lists (format 1 and 2), and which of them are UI test bundles.
public struct XCTestRunInfo: Sendable, Equatable {
    public struct Target: Sendable, Equatable {
        public var name: String
        public var isUI: Bool
    }
    public var targets: [Target]

    public static func read(_ url: URL) throws -> XCTestRunInfo {
        let data = try Data(contentsOf: url)
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw CocoaError(.propertyListReadCorrupt)
        }
        var targets: [Target] = []
        if let configs = plist["TestConfigurations"] as? [[String: Any]] {
            for config in configs {
                for t in config["TestTargets"] as? [[String: Any]] ?? [] {
                    guard let name = t["BlueprintName"] as? String else { continue }
                    if !targets.contains(where: { $0.name == name }) {
                        targets.append(Target(name: name, isUI: t["IsUITestBundle"] as? Bool ?? false))
                    }
                }
            }
        } else {
            for (key, value) in plist where !key.hasPrefix("__") {
                guard let t = value as? [String: Any] else { continue }
                targets.append(Target(name: key, isUI: t["IsUITestBundle"] as? Bool ?? false))
            }
            targets.sort { $0.name < $1.name }
        }
        return XCTestRunInfo(targets: targets)
    }

    /// `-only-testing` / `-skip-testing` arguments for a job's filters.
    public func filterArgs(kind: TestKind, only: [String], skip: [String]) -> [String] {
        var args: [String] = []
        if !only.isEmpty {
            args += only.map { "-only-testing:\($0)" }
        } else if kind != .all {
            let wanted = targets.filter { kind == .ui ? $0.isUI : !$0.isUI }
            args += wanted.map { "-only-testing:\($0.name)" }
        }
        args += skip.map { "-skip-testing:\($0)" }
        return args
    }
}

/// What `xcrun xcresulttool get test-results summary` says, reduced to what a client needs.
public struct XCResultSummary: Sendable, Equatable {
    public var result: String
    public var passed: Int
    public var failed: Int
    public var skipped: Int
    public var total: Int
    public var failures: [TestFailure]

    public static func parse(_ data: Data) throws -> XCResultSummary {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.coderReadCorrupt)
        }
        let failures = (json["testFailures"] as? [[String: Any]] ?? []).map { f -> TestFailure in
            let target = f["targetName"] as? String
            let name = f["testIdentifierString"] as? String ?? f["testName"] as? String ?? "?"
            let test = target.map { name.hasPrefix($0 + "/") ? name : "\($0)/\(name)" } ?? name
            return TestFailure(test: test, target: target, message: f["failureText"] as? String ?? "")
        }
        let failed = json["failedTests"] as? Int ?? 0
        return XCResultSummary(result: json["result"] as? String ?? "unknown", passed: json["passedTests"] as? Int ?? 0,
                               failed: failed, skipped: json["skippedTests"] as? Int ?? 0,
                               total: json["totalTestCount"] as? Int ?? 0, failures: failures)
    }
}

/// Lines from an xcodebuild log worth showing when a build fails.
public func buildErrors(fromLog text: String, limit: Int = 20) -> [String] {
    var seen = Set<String>()
    var out: [String] = []
    for line in text.split(separator: "\n") {
        let l = line.trimmingCharacters(in: .whitespaces)
        guard l.contains(" error: ") || l.hasPrefix("error: ") || l.hasPrefix("xcodebuild: error:") else { continue }
        if seen.insert(l).inserted { out.append(l) }
        if out.count >= limit { break }
    }
    return out
}

/// `xcodebuild -enumerate-tests -test-enumeration-style flat -test-enumeration-format json` output.
public enum TestEnumeration {
    public static func parse(_ data: Data) throws -> [String] {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw CocoaError(.coderReadCorrupt) }
        var out: [String] = []
        for v in json["values"] as? [[String: Any]] ?? [] {
            for t in v["enabledTests"] as? [[String: Any]] ?? [] {
                if let id = t["identifier"] as? String, !out.contains(id) { out.append(id) }
            }
        }
        return out
    }
}

/// Deals test classes into shards.
public enum ShardPlanner {
    /// `Target/Class/test()` → `Target/Class` (deeper Swift Testing suites stay with their top-level suite).
    public static func classOf(_ test: String) -> String {
        let parts = test.split(separator: "/")
        return parts.count >= 2 ? parts.prefix(2).joined(separator: "/") : test
    }

    /// Longest-processing-time first: each class, heaviest first, onto the group with the least work so far.
    /// A class without history weighs its test count times a per-test estimate: the lower median of known classes
    /// in the same target (UI and unit targets differ by orders of magnitude), else of all known classes, else 1s.
    public static func plan(tests: [String], shards: Int, durations: [String: Double]) -> [[String]] {
        var counts: [String: Int] = [:]
        var order: [String] = []
        for t in tests {
            let c = classOf(t)
            if counts[c] == nil { order.append(c) }
            counts[c, default: 0] += 1
        }
        func lowerMedian(_ xs: [Double]) -> Double? { xs.isEmpty ? nil : xs.sorted()[(xs.count - 1) / 2] }
        let target = { (c: String) in String(c.split(separator: "/").first ?? Substring(c)) }
        let known = durations.compactMap { k, v in counts[k].map { (k, v / Double($0)) } }
        let global = lowerMedian(known.map(\.1)) ?? 1.0
        func estimate(_ c: String) -> Double {
            if let d = durations[c] { return d }
            let sameTarget = known.filter { target($0.0) == target(c) }.map(\.1)
            return Double(counts[c]!) * (lowerMedian(sameTarget) ?? global)
        }
        let weighted = order.map { ($0, estimate($0)) }.sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
        let n = max(1, min(shards, weighted.count))
        var groups = Array(repeating: [String](), count: n)
        var load = Array(repeating: 0.0, count: n)
        for (c, w) in weighted {
            let i = load.indices.min { load[$0] != load[$1] ? load[$0] < load[$1] : $0 < $1 }!
            groups[i].append(c)
            load[i] += w
        }
        return groups.filter { !$0.isEmpty }.map { $0.sorted() }
    }

    /// Seconds per `Target/Class` from `xcresulttool get test-results tests`, keyed like the test list: by each
    /// test case's identifier (`Class/test()`), not by suite names, which for Swift Testing are display names
    /// ("Brief cards: evening preview") rather than the type the test list uses.
    public static func classDurations(fromTestResults data: Data) throws -> [String: Double] {
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw CocoaError(.coderReadCorrupt) }
        var out: [String: Double] = [:]
        func walk(_ node: [String: Any], target: String?) {
            let type = node["nodeType"] as? String ?? ""
            let target = type.hasSuffix("test bundle") ? (node["name"] as? String) : target
            if type == "Test Case" {
                guard let target, let id = node["nodeIdentifier"] as? String ?? node["name"] as? String,
                      let cls = id.split(separator: "/").first, id.contains("/") else { return }
                out["\(target)/\(cls)", default: 0] += node["durationInSeconds"] as? Double ?? 0
                return
            }
            for c in node["children"] as? [[String: Any]] ?? [] { walk(c, target: target) }
        }
        for n in json["testNodes"] as? [[String: Any]] ?? [] { walk(n, target: nil) }
        return out
    }
}

/// `xcresulttool export attachments` manifest: test identifier → exported files.
public enum AttachmentManifest {
    public static func parse(_ data: Data, directory: URL) throws -> [String: [String]] {
        guard let list = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw CocoaError(.coderReadCorrupt) }
        var out: [String: [String]] = [:]
        for entry in list {
            guard let id = entry["testIdentifier"] as? String else { continue }
            for a in entry["attachments"] as? [[String: Any]] ?? [] {
                guard let name = a["exportedFileName"] as? String else { continue }
                out[id, default: []].append(directory.appendingPathComponent(name).path)
            }
        }
        return out
    }

    /// Adds each failure's files; manifest ids omit the target (`Class/test()`), failures carry it.
    public static func attach(_ files: [String: [String]], to failures: [TestFailure]) -> [TestFailure] {
        failures.map { f in
            var f = f
            let matches = files.filter { id, _ in f.test == id || f.test.hasSuffix("/" + id) }.flatMap(\.value)
            if !matches.isEmpty { f.attachments = Array(Set(matches)).sorted() }
            return f
        }
    }
}
