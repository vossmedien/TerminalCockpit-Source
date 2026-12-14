import CoreDomain
import Foundation
import PersistenceAPI

/// A project folder the user moved outside the app. The app only follows the same folder: it
/// never copies, creates or deletes anything there.
public struct ProjectRelocation: Equatable, Sendable {
    /// Canonical absolute path of the existing directory.
    public let path: String

    public init(directory url: URL) throws {
        guard url.isFileURL else { throw ProjectRelocationError.notAFileURL }
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory) else {
            throw ProjectRelocationError.missing
        }
        guard isDirectory.boolValue else { throw ProjectRelocationError.notDirectory }
        guard FileManager.default.isReadableFile(atPath: resolved.path),
              FileManager.default.isExecutableFile(atPath: resolved.path)
        else { throw ProjectRelocationError.unreadable }
        path = resolved.path
    }
}

/// What one project update changed; counts name the rows that really carried the old path.
public struct ProjectUpdateOutcome: Equatable, Sendable {
    public let project: PersistedProject
    public let rewrittenSessionReferences: Int
    public let rewrittenWorktrees: Int

    public init(project: PersistedProject, rewrittenSessionReferences: Int, rewrittenWorktrees: Int) {
        self.project = project
        self.rewrittenSessionReferences = rewrittenSessionReferences
        self.rewrittenWorktrees = rewrittenWorktrees
    }
}

/// Prefix-exact path rewriting for the workspace snapshot. A folder `Repo2` never matches `Repo`,
/// and `repo` matches `Repo` because APFS treats both spellings as one folder.
public enum ProjectPathRewrite {
    public struct Counts: Equatable, Sendable {
        public var sessionReferences = 0
        public var worktrees = 0
    }

    /// APFS is case-insensitive by default: two spellings of one folder are the same folder.
    public static func samePath(_ lhs: String, _ rhs: String) -> Bool {
        trimmed(lhs).compare(trimmed(rhs), options: [.caseInsensitive]) == .orderedSame
    }

    public static func path(_ value: String, from old: String, to new: String) -> String? {
        let old = trimmed(old)
        guard !old.isEmpty, !samePath(old, new) else { return nil }
        guard let match = value.range(of: old, options: [.caseInsensitive, .anchored]) else { return nil }
        let remainder = value[match.upperBound...]
        guard remainder.isEmpty || remainder.hasPrefix("/") else { return nil }
        return new + remainder
    }

    /// Rewrites every session reference of `projectID` that lies under the old path: its working
    /// directory (a worker's worktree included) and its approved memory root. Sessions of another
    /// project stay untouched, so a nested project keeps its own path and references consistent.
    @discardableResult
    public static func apply(
        to workspace: inout PersistedWorkspace, projectID: ProjectID, from old: String, to new: String,
    ) -> Counts {
        var counts = Counts()
        for index in workspace.sessions.indices {
            let session = workspace.sessions[index]
            guard session.projectID == projectID else { continue }
            var changed = false
            if let directory = session.workingDirectory,
               let rewritten = path(directory, from: old, to: new) {
                if !samePath(directory, old) {
                    counts.worktrees += 1
                }
                workspace.sessions[index].workingDirectory = rewritten
                changed = true
            }
            if let root = session.memory.approvedRootPath,
               let rewritten = path(root, from: old, to: new) {
                workspace.sessions[index].memory = MemoryPackConfiguration(
                    scope: session.memory.scope,
                    approvedRootPath: rewritten,
                    ownerAccountID: session.memory.ownerAccountID,
                )
                changed = true
            }
            if changed {
                counts.sessionReferences += 1
            }
        }
        return counts
    }

    private static func trimmed(_ path: String) -> String {
        var path = path
        while path.count > 1, path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }
}

public enum ProjectRelocationError: Error, Equatable, Sendable {
    case missing
    case notAFileURL
    case notDirectory
    case unreadable
}
