import Foundation

public struct SourceInfo: Sendable, Equatable {
    public var repo: String?
    public var sha: String?
    public var fingerprint: String
    public var dirty: Bool
    public var gitRoot: String?
}

/// Hashes the source tree a build depends on. In a git checkout: the tree hash of `paths` at HEAD plus the
/// working-tree diff and untracked files under them (cheap: git does the hashing). Elsewhere: path, size and
/// modification time of every file (no content reads), skipping build output.
public enum Fingerprint {
    public static var git = "/usr/bin/git"

    public static func gitRoot(of dir: String) -> String? {
        let r = shell(git, ["-C", dir, "rev-parse", "--show-toplevel"])
        return r.status == 0 && !r.output.isEmpty ? r.output : nil
    }

    public static func compute(dir: String, paths: [String]? = nil) -> SourceInfo {
        if let root = gitRoot(of: dir) {
            return computeGit(root: root, scopes: paths ?? [dir])
        }
        return SourceInfo(repo: nil, sha: nil, fingerprint: computeWalk(dir: dir), dirty: false, gitRoot: nil)
    }

    private static func relative(_ path: String, to root: String) -> String {
        let p = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        let r = URL(fileURLWithPath: root).standardizedFileURL.resolvingSymlinksInPath().path
        if p == r { return "." }
        return p.hasPrefix(r + "/") ? String(p.dropFirst(r.count + 1)) : p
    }

    static func computeGit(root: String, scopes: [String]) -> SourceInfo {
        let rel = scopes.map { relative($0, to: root) }
        let sha = shell(git, ["-C", root, "rev-parse", "HEAD"]).output
        let repo = shell(git, ["-C", root, "remote", "get-url", "origin"])
        var parts: [String] = []
        for r in rel {
            let spec = r == "." ? "HEAD^{tree}" : "HEAD:\(r)"
            parts.append("tree \(r) \(shell(git, ["-C", root, "rev-parse", spec]).output)")
        }
        // Working-tree changes to tracked files, then untracked (not ignored) files, both limited to the scopes.
        let diff = CommandRunner().run(git, ["-C", root, "diff", "--binary", "HEAD", "--"] + rel, capture: true, timeout: 120)
        let untracked = shell(git, ["-C", root, "ls-files", "--others", "--exclude-standard", "--"] + rel).output
        var dirty = !diff.output.isEmpty
        parts.append("diff \(sha256(diff.output))")
        if !untracked.isEmpty {
            dirty = true
            let files = untracked.split(separator: "\n").map(String.init).sorted()
            let hashes = shell(git, ["-C", root, "hash-object", "--"] + files).output
            parts.append("untracked \(sha256(zip(files, hashes.split(separator: "\n")).map { "\($0) \($1)" }.joined(separator: "\n")))")
        }
        return SourceInfo(repo: repo.status == 0 ? repo.output : nil, sha: sha.isEmpty ? nil : sha,
                          fingerprint: sha256(parts.joined(separator: "\n")), dirty: dirty, gitRoot: root)
    }

    static let skippedNames: Set<String> = [".git", "build", "DerivedData", ".build", "xcuserdata", ".swiftpm", "Pods", "node_modules", ".DS_Store"]

    static func computeWalk(dir: String) -> String {
        let base = URL(fileURLWithPath: dir).standardizedFileURL
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey]
        guard let walker = FileManager.default.enumerator(at: base, includingPropertiesForKeys: keys) else { return sha256(dir) }
        var lines: [String] = []
        for case let url as URL in walker {
            let name = url.lastPathComponent
            if skippedNames.contains(name) || name.hasSuffix(".xcresult") {
                walker.skipDescendants()
                continue
            }
            guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isDirectory != true else { continue }
            let rel = String(url.standardizedFileURL.path.dropFirst(base.path.count))
            lines.append("\(rel) \(v.fileSize ?? 0) \(v.contentModificationDate?.timeIntervalSince1970 ?? 0)")
        }
        return sha256(lines.sorted().joined(separator: "\n"))
    }

    /// The whole working tree as a patch on HEAD, untracked (not ignored) files included, built in a temporary
    /// index so the user's index is never touched. nil when the tree is clean.
    public static func fullPatch(root: String) -> Data? {
        // A temporary index and a temporary object directory (the repository's objects as alternates): `git add`
        // writes blobs, and they must not land in the user's repository.
        let scratch = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("simq-patch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: scratch) }
        try? FileManager.default.createDirectory(at: scratch.appendingPathComponent("objects"), withIntermediateDirectories: true)
        let common = shell(git, ["-C", root, "rev-parse", "--path-format=absolute", "--git-common-dir"])
        guard common.status == 0 else { return nil }
        let env = ["GIT_INDEX_FILE": scratch.appendingPathComponent("index").path,
                   "GIT_OBJECT_DIRECTORY": scratch.appendingPathComponent("objects").path,
                   "GIT_ALTERNATE_OBJECT_DIRECTORIES": URL(fileURLWithPath: common.output).appendingPathComponent("objects").path]
        let runner = CommandRunner()
        guard runner.run(git, ["-C", root, "read-tree", "HEAD"], env: env, timeout: 120).status == 0,
              runner.run(git, ["-C", root, "add", "-A"], env: env, timeout: 300).status == 0 else { return nil }
        let r = runner.run(git, ["-C", root, "diff", "--cached", "--binary", "HEAD"], env: env, capture: true, timeout: 300)
        return r.status == 0 && !r.output.isEmpty ? Data(r.output.utf8) : nil
    }

    /// `git diff --binary HEAD` for the remote-worker seam: the tracked changes on top of `sha`.
    public static func patch(root: String) -> Data? {
        let r = CommandRunner().run(git, ["-C", root, "diff", "--binary", "HEAD"], capture: true, timeout: 120)
        return r.status == 0 && !r.output.isEmpty ? Data(r.output.utf8) : nil
    }
}
