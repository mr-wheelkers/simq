import Foundation

/// The small TOML subset `.simq.toml` uses: `key = "string" | 'string' | 123 | true | ["a", "b"]`, `#` comments,
/// and an optional `[section]` whose keys become `section.key`.
public enum MiniTOML {
    public enum Value: Equatable, Sendable {
        case string(String), int(Int), bool(Bool), array([String])
        public var string: String? { if case .string(let s) = self { return s }; return nil }
        public var int: Int? { if case .int(let i) = self { return i }; return nil }
        public var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
        public var array: [String]? {
            if case .array(let a) = self { return a }
            if case .string(let s) = self { return [s] }
            return nil
        }
    }

    public struct ParseError: Error, CustomStringConvertible {
        public var line: Int, message: String
        public var description: String { "line \(line): \(message)" }
    }

    public static func parse(_ text: String) throws -> [String: Value] {
        var out: [String: Value] = [:]
        var section = ""
        for (i, raw) in text.components(separatedBy: .newlines).enumerated() {
            let line = stripComment(raw).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                section = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                continue
            }
            guard let eq = line.firstIndex(of: "=") else { throw ParseError(line: i + 1, message: "expected key = value") }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            let valueText = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { throw ParseError(line: i + 1, message: "empty key") }
            out[section.isEmpty ? key : "\(section).\(key)"] = try value(valueText, line: i + 1)
        }
        return out
    }

    private static func stripComment(_ line: String) -> String {
        var inString: Character? = nil
        for (idx, ch) in zip(line.indices, line) {
            if let q = inString { if ch == q { inString = nil } }
            else if ch == "\"" || ch == "'" { inString = ch }
            else if ch == "#" { return String(line[..<idx]) }
        }
        return line
    }

    private static func value(_ text: String, line: Int) throws -> Value {
        if text == "true" { return .bool(true) }
        if text == "false" { return .bool(false) }
        if let i = Int(text) { return .int(i) }
        if let s = quoted(text) { return .string(s) }
        if text.hasPrefix("[") && text.hasSuffix("]") {
            let inner = text.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
            if inner.isEmpty { return .array([]) }
            var items: [String] = []
            var current = ""
            var quote: Character? = nil
            for ch in inner {
                if let q = quote {
                    current.append(ch)
                    if ch == q { quote = nil }
                } else if ch == "\"" || ch == "'" {
                    quote = ch; current.append(ch)
                } else if ch == "," {
                    items.append(current); current = ""
                } else {
                    current.append(ch)
                }
            }
            if !current.trimmingCharacters(in: .whitespaces).isEmpty { items.append(current) }
            return .array(try items.map {
                let t = $0.trimmingCharacters(in: .whitespaces)
                guard let s = quoted(t) else { throw ParseError(line: line, message: "array items must be strings: \(t)") }
                return s
            })
        }
        throw ParseError(line: line, message: "cannot read value \(text)")
    }

    private static func quoted(_ t: String) -> String? {
        guard t.count >= 2, let f = t.first, f == "\"" || f == "'", t.last == f else { return nil }
        let inner = String(t.dropFirst().dropLast())
        return f == "\"" ? inner.replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\") : inner
    }
}

/// Per-project settings from `.simq.toml` (all optional):
///
///     workdir = "ios"                 # where xcodebuild runs, relative to this file
///     project = "App.xcodeproj"       # or: workspace = "App.xcworkspace"
///     scheme = "App"
///     test_plan = "Fast"
///     generate = "xcodegen"           # run before building when the source changed
///     build_args = ["-skipPackagePluginValidation"]
///     skip = ["AppUITests/SlowTests"] # skipped unless --only is given
///     fingerprint = ["ios"]           # what counts as "the source changed" (default: workdir)
///     device = "iPhone 17"
///     runtime = "26.5"
///     platform = "watchOS"            # iOS (default) or watchOS; inferred from device or the project's SDKROOT
///     timeout = 1800                  # test run wall clock, seconds
///     build_timeout = 1800
///     test_timeout = 600              # per test, handed to XCTest
///     idle_timeout = 900              # kill xcodebuild after this long without output (0 = off)
///     snapshot = true                 # build sha + patch in simq's own checkout (warm across worktrees)
///     shards = 2                      # split the run over up to 2 workers by test class
public struct ProjectConfig: Sendable, Equatable {
    public var configFile: String?
    public var baseDir: String
    public var workdir: String
    public var project: String?
    public var workspace: String?
    public var scheme: String?
    public var testPlan: String?
    public var configuration: String?
    public var generate: String?
    public var buildArgs: [String] = []
    public var skip: [String] = []
    public var fingerprintPaths: [String] = []
    public var device: String?
    public var runtime: String?
    /// "iOS" or "watchOS"; nil = inferred (`inferredPlatform`).
    public var platform: String?
    public var timeout: Int?
    public var buildTimeout: Int?
    public var testTimeout: Int?
    public var idleTimeout: Int?
    public var snapshot = false
    public var shards: Int?

    public static let fileName = ".simq.toml"

    /// Looks for `.simq.toml` from `dir` up to the git root (or `dir` itself outside git), then fills in what is
    /// missing by looking for a single workspace or project in the working directory.
    public static func load(from dir: String) throws -> ProjectConfig {
        let start = URL(fileURLWithPath: dir).standardizedFileURL
        // Up to the git root; outside git, up to the home directory (never past it).
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        let stop = Fingerprint.gitRoot(of: start.path).map { URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path }
        var cursor = start
        var found: URL?
        for _ in 0..<12 {
            let candidate = cursor.appendingPathComponent(fileName)
            if FileManager.default.fileExists(atPath: candidate.path) { found = candidate; break }
            let here = cursor.resolvingSymlinksInPath().path
            if here == stop || cursor.path == home || cursor.path == "/" { break }
            cursor = cursor.deletingLastPathComponent()
        }
        var cfg = ProjectConfig(configFile: found?.path, baseDir: (found?.deletingLastPathComponent() ?? start).path,
                                workdir: (found?.deletingLastPathComponent() ?? start).path)
        if let found {
            let values = try MiniTOML.parse(try String(contentsOf: found, encoding: .utf8))
            try cfg.apply(values)
        }
        cfg.autodetect()
        return cfg
    }

    mutating func apply(_ v: [String: MiniTOML.Value]) throws {
        let known: Set<String> = ["workdir", "project", "workspace", "scheme", "test_plan", "configuration", "generate",
                                  "build_args", "skip", "fingerprint", "device", "runtime", "platform", "timeout", "build_timeout",
                                  "test_timeout", "idle_timeout", "snapshot", "shards"]
        if let unknown = v.keys.first(where: { !known.contains($0) }) {
            throw MiniTOML.ParseError(line: 0, message: "unknown key \(unknown) in \(configFile ?? ProjectConfig.fileName)")
        }
        if let w = v["workdir"]?.string { workdir = URL(fileURLWithPath: w, relativeTo: URL(fileURLWithPath: baseDir + "/")).standardizedFileURL.path }
        project = v["project"]?.string ?? project
        workspace = v["workspace"]?.string ?? workspace
        scheme = v["scheme"]?.string ?? scheme
        testPlan = v["test_plan"]?.string ?? testPlan
        configuration = v["configuration"]?.string ?? configuration
        generate = v["generate"]?.string ?? generate
        buildArgs = v["build_args"]?.array ?? buildArgs
        skip = v["skip"]?.array ?? skip
        fingerprintPaths = (v["fingerprint"]?.array ?? []).map {
            URL(fileURLWithPath: $0, relativeTo: URL(fileURLWithPath: baseDir + "/")).standardizedFileURL.path
        }
        device = v["device"]?.string ?? device
        runtime = v["runtime"]?.string ?? runtime
        if let p = v["platform"]?.string {
            guard let norm = Self.normalizePlatform(p) else {
                throw MiniTOML.ParseError(line: 0, message: "platform is iOS or watchOS, not \(p)")
            }
            platform = norm
        }
        timeout = v["timeout"]?.int ?? timeout
        buildTimeout = v["build_timeout"]?.int ?? buildTimeout
        testTimeout = v["test_timeout"]?.int ?? testTimeout
        idleTimeout = v["idle_timeout"]?.int ?? idleTimeout
        snapshot = v["snapshot"]?.bool ?? snapshot
        shards = v["shards"]?.int ?? shards
    }

    mutating func autodetect() {
        // A generated project may or may not exist yet; picking it up would make the same config mean two
        // different builds. Leave it to xcodebuild (it finds the only project in the directory).
        if generate != nil && project == nil && workspace == nil { return }
        guard project == nil && workspace == nil else {
            if scheme == nil { scheme = ((workspace ?? project)! as NSString).lastPathComponent.components(separatedBy: ".").first }
            return
        }
        let entries = ((try? FileManager.default.contentsOfDirectory(atPath: workdir)) ?? []).sorted()
        let workspaces = entries.filter { $0.hasSuffix(".xcworkspace") }
        let projects = entries.filter { $0.hasSuffix(".xcodeproj") }
        if workspaces.count == 1 { workspace = workspaces[0] }
        else if projects.count == 1 { project = projects[0] }
        if scheme == nil, let c = workspace ?? project { scheme = (c as NSString).deletingPathExtension }
    }

    /// "ios" → "iOS", "watchos" → "watchOS"; nil for anything else.
    public static func normalizePlatform(_ p: String) -> String? {
        switch p.lowercased() {
        case "ios": return "iOS"
        case "watchos": return "watchOS"
        default: return nil
        }
    }

    /// The platform the tests run on: `platform` when set; else from the device name (an Apple Watch model is
    /// watchOS); else from the project file, when its targets build only for watchOS (`SDKROOT = watchos`);
    /// else nil, which means iOS.
    public func inferredPlatform(device: String? = nil) -> String? {
        if let platform { return platform }
        if let d = device ?? self.device { return d.lowercased().hasPrefix("apple watch") ? "watchOS" : "iOS" }
        guard let project else { return nil }
        let pbx = URL(fileURLWithPath: workdir).appendingPathComponent(project).appendingPathComponent("project.pbxproj")
        guard let text = try? String(contentsOf: pbx, encoding: .utf8) else { return nil }
        let sdks = Set(text.split(separator: "\n").compactMap { line -> String? in
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("SDKROOT = ") else { return nil }
            return t.dropFirst("SDKROOT = ".count).trimmingCharacters(in: CharacterSet(charactersIn: "; \""))
        })
        return sdks == ["watchos"] ? "watchOS" : nil
    }

    public func buildSpec() throws -> BuildSpec {
        guard let scheme else {
            throw MiniTOML.ParseError(line: 0, message: "no scheme: pass --scheme or set scheme in \(ProjectConfig.fileName) (no single project/workspace in \(workdir))")
        }
        // A project that `generate` creates may not exist yet; xcodebuild picks it up then.
        return BuildSpec(workdir: workdir, project: project, workspace: workspace, scheme: scheme, testPlan: testPlan,
                         configuration: configuration, generate: generate, buildArgs: buildArgs,
                         fingerprintPaths: fingerprintPaths)
    }
}
