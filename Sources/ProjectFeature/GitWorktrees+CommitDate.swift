import Foundation

public extension GitWorktrees {
    /// Reads the latest commit timestamp of a Git worktree from its `.git` metadata without spawning
    /// a subprocess. Returns `nil` when `path` is absent or not a Git worktree/repository.
    static func lastCommitDate(inWorktree path: String?) -> Date? {
        guard let path, !path.isEmpty else { return nil }
        let fileManager = FileManager.default
        let worktreeURL = URL(fileURLWithPath: path)
        let dotGitURL = worktreeURL.appending(path: ".git")
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: dotGitURL.path, isDirectory: &isDirectory) else { return nil }
        let gitDirURL: URL
        if isDirectory.boolValue {
            gitDirURL = dotGitURL
        } else if let text = try? String(contentsOf: dotGitURL, encoding: .utf8) {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("gitdir:") else { return nil }
            let target = trimmed.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !target.isEmpty else { return nil }
            gitDirURL = target.hasPrefix("/")
                ? URL(fileURLWithPath: target)
                : worktreeURL.appending(path: target).standardizedFileURL
        } else {
            return nil
        }
        let logURL = gitDirURL.appending(path: "logs/HEAD")
        if fileManager.fileExists(atPath: logURL.path) {
            return latestReflogCommitDate(at: logURL)
        }
        return refModificationDate(in: gitDirURL, fileManager: fileManager)
    }

    private static func latestReflogCommitDate(at logURL: URL) -> Date? {
        guard let contents = try? String(contentsOf: logURL, encoding: .utf8) else { return nil }
        let zeroSHA = String(repeating: "0", count: 40)
        for line in contents.split(whereSeparator: \.isNewline).reversed() {
            let parts = line.split(separator: "\t", maxSplits: 1)
            let tokens = parts[0].split(separator: " ")
            guard tokens.count >= 4 else { continue }
            let oldSHA = tokens[0], newSHA = tokens[1]
            let message = parts.count > 1 ? String(parts[1]) : ""
            guard oldSHA != newSHA, oldSHA != zeroSHA || message.hasPrefix("commit") else { continue }
            if let seconds = TimeInterval(tokens[tokens.count - 2]) {
                return Date(timeIntervalSince1970: seconds)
            }
        }
        return nil
    }

    private static func refModificationDate(in gitDirURL: URL, fileManager: FileManager) -> Date? {
        guard let head = try? String(contentsOf: gitDirURL.appending(path: "HEAD"), encoding: .utf8) else {
            return nil
        }
        let trimmed = head.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("ref:") else { return nil }
        let refPath = trimmed.dropFirst("ref:".count).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !refPath.isEmpty else { return nil }
        let commonDirURL: URL = if let common = try? String(
            contentsOf: gitDirURL.appending(path: "commondir"), encoding: .utf8,
        ) {
            gitDirURL.appending(path: common.trimmingCharacters(in: .whitespacesAndNewlines)).standardizedFileURL
        } else {
            gitDirURL
        }
        let refURL = commonDirURL.appending(path: refPath)
        guard fileManager.fileExists(atPath: refURL.path),
              let attrs = try? fileManager.attributesOfItem(atPath: refURL.path),
              let modified = attrs[.modificationDate] as? Date else { return nil }
        return modified
    }
}
