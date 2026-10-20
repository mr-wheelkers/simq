import Foundation

/// Minimal argument parsing: `--flag`, `--key value`, `--key=value`, repeatable keys, positionals.
struct Args {
    var positionals: [String] = []
    var values: [String: [String]] = [:]
    var flags: Set<String> = []

    init(_ argv: [String], flags known: Set<String>) throws {
        var i = 0
        while i < argv.count {
            let a = argv[i]
            if a == "--" { positionals += argv[(i + 1)...]; break }
            if a.hasPrefix("--") {
                let body = String(a.dropFirst(2))
                if let eq = body.firstIndex(of: "=") {
                    values[String(body[..<eq]), default: []].append(String(body[body.index(after: eq)...]))
                } else if known.contains(body) {
                    flags.insert(body)
                } else {
                    guard i + 1 < argv.count else { throw UsageError("--\(body) needs a value") }
                    values[body, default: []].append(argv[i + 1])
                    i += 1
                }
            } else if a.hasPrefix("-") && a.count == 2, let f = Self.short[a] {
                flags.insert(f)
            } else {
                positionals.append(a)
            }
            i += 1
        }
    }

    static let short = ["-w": "wait", "-f": "follow", "-q": "quiet", "-h": "help"]

    func value(_ key: String) -> String? { values[key]?.last }
    /// Repeatable and comma-separated: `--only A --only B,C`.
    func list(_ key: String) -> [String] {
        (values[key] ?? []).flatMap { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } }.filter { !$0.isEmpty }
    }
    func int(_ key: String) throws -> Int? {
        guard let v = value(key) else { return nil }
        guard let i = Int(v) else { throw UsageError("--\(key) wants a number, got \(v)") }
        return i
    }
    func has(_ flag: String) -> Bool { flags.contains(flag) }
}

struct UsageError: Error, CustomStringConvertible {
    var description: String
    init(_ d: String) { description = d }
}
