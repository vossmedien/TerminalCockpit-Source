import CoreDomain
import Foundation

/// Writes `<worktree-git-dir>/cockpit-allowlist.json` when a delegated worker worktree is created.
/// Because the file lives inside the worktree's `.git` metadata directory, `git status` stays clean
/// while `cockpit-diff-gate` (pre-commit / `check:diff`) enforces `owned_files` at commit time
/// across all four providers (Claude, Codex, OpenCode, Antigravity).
public enum WorktreeAllowlist {
    public static let fileName = "cockpit-allowlist.json"

    public struct Document: Codable, Equatable, Sendable {
        public var delegationID: String
        public var mode: DelegationExecutionMode
        public var ownedFiles: [String]
        public var createdAt: Date

        enum CodingKeys: String, CodingKey {
            case delegationID = "delegation_id"
            case mode
            case ownedFiles = "owned_files"
            case createdAt = "created_at"
        }

        public init(
            delegationID: String, mode: DelegationExecutionMode, ownedFiles: [String], createdAt: Date = Date(),
        ) {
            self.delegationID = delegationID
            self.mode = mode
            self.ownedFiles = ownedFiles
            self.createdAt = createdAt
        }
    }

    static func dotGit(above folder: URL) -> (url: URL, isDirectory: Bool)? {
        var current = folder.standardizedFileURL
        guard FileManager.default.fileExists(atPath: current.path) else { return nil }
        while true {
            let candidate = current.appending(path: ".git")
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory) {
                return (candidate, isDirectory.boolValue)
            }
            let parent = current.deletingLastPathComponent().standardizedFileURL
            guard parent.path != current.path else { return nil }
            current = parent
        }
    }

    /// Resolves the actual git metadata directory for a main checkout (`.git/` folder) or a linked
    /// worktree (`.git` file containing `gitdir: <path>`), without spawning a subprocess.
    public static func resolveGitDir(for worktree: URL) -> URL? {
        guard let found = dotGit(above: worktree) else { return nil }
        let dotGit = found.url
        if found.isDirectory {
            return dotGit.standardizedFileURL
        }
        guard let content = try? String(contentsOf: dotGit, encoding: .utf8) else { return nil }
        let prefix = "gitdir:"
        guard let line = content.split(whereSeparator: \.isNewline).first(where: {
            $0.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix(prefix)
        }) else { return nil }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let rawPath = trimmed.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawPath.isEmpty else { return nil }
        if rawPath.hasPrefix("/") {
            return URL(fileURLWithPath: rawPath, isDirectory: true).standardizedFileURL
        }
        return dotGit.deletingLastPathComponent().appending(path: rawPath, directoryHint: .isDirectory)
            .standardizedFileURL
    }

    /// Writes `cockpit-allowlist.json` atomically into the worktree's git metadata directory.
    /// Returns the written file URL, or nil if `ownedFiles` is empty or `.git` cannot be resolved.
    @discardableResult
    public static func write(
        delegationID: String, ownedFiles: [String], mode: DelegationExecutionMode = .single,
        in worktree: URL, now: Date = Date(),
    ) throws -> URL? {
        let cleaned = ownedFiles
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && DelegationContract.deviceResourceName($0) == nil }
        guard !cleaned.isEmpty, let gitDir = resolveGitDir(for: worktree) else { return nil }
        let allowed = withPatchPaths(cleaned, in: worktree)
        let target = gitDir.appending(path: fileName)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let payload = Document(delegationID: delegationID, mode: mode, ownedFiles: allowed, createdAt: now)
        try encoder.encode(payload).write(to: target, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        return target
    }

    static func withPatchPaths(_ owned: [String], in worktree: URL) -> [String] {
        var result = owned
        for entry in owned where entry.hasSuffix(".patch") || entry.hasSuffix(".diff") {
            guard !entry.hasPrefix("/"), !entry.split(separator: "/").contains(".."),
                  let data = try? Data(contentsOf: worktree.appending(path: entry)),
                  let text = String(data: data, encoding: .utf8) else { continue }
            for path in patchPaths(in: text) where !result.contains(path) {
                result.append(path)
            }
        }
        return result
    }

    /// The repository-relative paths a unified diff touches (old and new side, so renames and deletions count).
    public static func patchPaths(in patch: String) -> [String] {
        var paths: [String] = []
        func add(_ raw: Substring) {
            var name = raw.split(separator: "\t", maxSplits: 1).first.map(String.init) ?? String(raw)
            guard name != "/dev/null", name.hasPrefix("a/") || name.hasPrefix("b/") else { return }
            name = String(name.dropFirst(2))
            guard !name.isEmpty, !name.hasPrefix("/"), !name.split(separator: "/").contains(".."),
                  !paths.contains(name) else { return }
            paths.append(name)
        }
        for line in patch.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("+++ ") {
                add(line.dropFirst(4))
            } else if line.hasPrefix("--- ") {
                add(line.dropFirst(4))
            }
        }
        return paths
    }

    @discardableResult
    public static func remove(delegationID: String, in worktree: URL) -> Bool {
        guard let gitDir = resolveGitDir(for: worktree) else { return false }
        let target = gitDir.appending(path: fileName)
        guard names(delegationID, at: target) else { return false }
        let aside = gitDir.appending(path: fileName + ".release-" + UUID().uuidString)
        guard rename(target.path, aside.path) == 0 else { return false }
        guard names(delegationID, at: aside) else {
            if renamex_np(aside.path, target.path, UInt32(RENAME_EXCL)) != 0 {
                try? FileManager.default.removeItem(at: aside)
            }
            return false
        }
        return (try? FileManager.default.removeItem(at: aside)) != nil
    }

    private static func names(_ delegationID: String, at file: URL) -> Bool {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: file),
              let document = try? decoder.decode(Document.self, from: data) else { return false }
        return document.delegationID == delegationID
    }

    public static func isMainCheckout(_ worktree: URL) -> Bool {
        dotGit(above: worktree)?.isDirectory == true
    }

    public static func write(for contract: DelegationContract?, delegationID: String, in worktree: URL) {
        guard let contract, !contract.ownedFiles.isEmpty else { return }
        _ = try? write(
            delegationID: delegationID, ownedFiles: contract.ownedFiles,
            mode: contract.executionMode ?? .single, in: worktree,
        )
    }
}
