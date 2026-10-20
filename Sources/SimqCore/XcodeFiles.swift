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
