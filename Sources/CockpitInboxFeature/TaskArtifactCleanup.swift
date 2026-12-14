import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// Immutable retirement intent, attached to the original task, never a replacement task or Goal.
public struct TaskArtifactCleanupManifest: Codable, Equatable, Sendable, Identifiable {
    public let taskID: UUID
    public let sessionID: UUID
    public let projectID: UUID
    public let accountID: UUID
    public let historyAccountID: UUID
    public let threadID: String
    public let goalCreatedAt: Int64
    public let goalObjectiveSHA256: String
    public let delegationID: String?
    public let workingDirectory: String
    public let repository: String
    public let repositoryIdentity: TaskArtifactCleanupIdentity
    public let defaultBranch: String
    public let sourceHead: String
    public let delivery: TaskArtifactCleanupDelivery
    public let artifacts: [TaskArtifactCleanupArtifact]
    public var id: UUID {
        taskID
    }

    public func validate() throws {
        guard !threadID.isEmpty, threadID.utf8.count <= 100, goalCreatedAt > 0,
              Self.hash(goalObjectiveSHA256, count: 64),
              Self.path(workingDirectory), Self.path(repository),
              ["main", "master"].contains(defaultBranch), Self.hash(sourceHead, count: 40),
              repositoryIdentity.isValid, Self.hash(delivery.revision, count: 40),
              Self.path(delivery.deliveredPath), Self.hash(delivery.sha256, count: 64),
              !artifacts.isEmpty, artifacts.count <= 24,
              Set(artifacts.map(\.id)).count == artifacts.count else { throw TaskArtifactCleanupError.invalid }
        try artifacts.forEach(validateArtifact)
        try validateDelivery()
        for first in artifacts {
            guard !artifacts.contains(where: {
                $0.id != first.id && $0.host == first.host
                    && (Self.contains(first.identity.realPath, $0.identity.realPath)
                        || Self.contains($0.identity.realPath, first.identity.realPath))
            }), first.handoffs.allSatisfy({ handoff in
                !artifacts.contains(where: { $0.host == first.host && Self.contains($0.path, handoff.destination) })
            }) else { throw TaskArtifactCleanupError.invalid }
        }
    }

    private func validateArtifact(_ artifact: TaskArtifactCleanupArtifact) throws {
        guard Self.path(artifact.path), !artifact.owner.isEmpty, artifact.owner.utf8.count <= 200,
              artifact.handoffs.count <= 24, artifact.identity.isValid,
              artifact.handoffs.allSatisfy({ Self.path($0.destination) && Self.hash($0.sha256, count: 64) }),
              artifact.path != repository,
              !Self.contains(artifact.path, delivery.manifestPath ?? repository),
              !Self.contains(artifact.path, delivery.deliveredPath) else { throw TaskArtifactCleanupError.invalid }
        if artifact.kind == .worktree {
            guard artifact.host == .developmentMac, artifact.path == workingDirectory,
                  artifact.identity.realPath != repositoryIdentity.realPath,
                  artifact.identity.device != repositoryIdentity.device || artifact.identity.inode != repositoryIdentity
                  .inode,
                  let branch = artifact.branch else { throw TaskArtifactCleanupError.invalid }
            _ = try GitWorktrees.Plan(
                repository: URL(fileURLWithPath: repository), directory: URL(fileURLWithPath: artifact.path),
                branch: branch,
            )
        } else {
            guard artifact.host == .buildHost, artifact.branch == nil,
                  let origin = artifact.originSHA256, Self.hash(origin, count: 64) else {
                throw TaskArtifactCleanupError.invalid
            }
        }
        if artifact.kind == .simulator {
            guard let udid = artifact.simulatorID, UUID(uuidString: udid) != nil,
                  artifact.path.hasSuffix("/" + udid), artifact.simulatorRuntime != nil,
                  artifact.simulatorName != nil else { throw TaskArtifactCleanupError.invalid }
        }
    }

    private func validateDelivery() throws {
        switch delivery.kind {
        case .guardedNativeRelease:
            guard let path = delivery.manifestPath, Self.path(path),
                  let hash = delivery.manifestSHA256, Self.hash(hash, count: 64) else {
                throw TaskArtifactCleanupError.invalid
            }
        case .exportedFile:
            guard let path = delivery.sourceRelativePath, !path.isEmpty, path.utf8.count <= 1024,
                  !path.hasPrefix("/"), !path.contains("\0"), !path.contains("\n"),
                  !path.split(separator: "/").contains("..") else { throw TaskArtifactCleanupError.invalid }
        }
    }

    public static func contains(_ root: String, _ path: String) -> Bool {
        path == root || path.hasPrefix(root + "/")
    }

    private static func path(_ value: String) -> Bool {
        value.hasPrefix("/") && value.utf8.count <= 4096 && !value.contains("\0") && !value.contains("\n")
            && value != "/" && URL(fileURLWithPath: value).standardizedFileURL.path == value
    }

    private static func hash(_ value: String, count: Int) -> Bool {
        value.utf8.count == count && value.utf8.allSatisfy { (48 ... 57).contains($0) || (97 ... 102).contains($0) }
    }
}

public struct TaskArtifactCleanupIdentity: Codable, Equatable, Sendable {
    public let device: UInt64
    public let inode: UInt64
    public let mode: UInt32
    public let uid: UInt32
    public let birthtime: String
    public let realPath: String
    public let volumeUUID: String

    var isValid: Bool {
        inode != 0 && !birthtime.isEmpty && realPath.hasPrefix("/") && UUID(uuidString: volumeUUID) != nil
    }
}

public struct TaskArtifactCleanupDelivery: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case guardedNativeRelease, exportedFile }
    public let kind: Kind
    public let revision: String
    public let manifestPath: String?
    public let manifestSHA256: String?
    public let deliveredPath: String
    public let sha256: String
    public let sourceRelativePath: String?
}

public struct TaskArtifactCleanupArtifact: Codable, Equatable, Sendable, Identifiable {
    public enum Host: String, Codable, Sendable { case developmentMac, buildHost }
    public enum Kind: String, Codable, Sendable { case worktree, scratch, ssdScratch, simulator }
    public let id: UUID
    public let host: Host
    public let kind: Kind
    public let path: String
    public let identity: TaskArtifactCleanupIdentity
    public let owner: String
    public let branch: String?
    public let simulatorID: String?
    public let simulatorName: String?
    public let simulatorRuntime: String?
    /// Hash of the private creation-time task binding inside an BuildHost object; never inferred from its name.
    public let originSHA256: String?
    /// Missing original data holds only this object; a verified exact destination is the handback.
    public let handoffs: [TaskArtifactCleanupHandoff]
}

public struct TaskArtifactCleanupHandoff: Codable, Equatable, Sendable {
    public let destination: String
    public let sha256: String
}

public enum TaskArtifactCleanupPhase: String, Codable, Sendable {
    case pending, executing, held, failed, unknown, removed, absentAfterUncertainEffect

    public var isAbsent: Bool {
        self == .removed || self == .absentAfterUncertainEffect
    }
}

public struct TaskArtifactCleanupSpace: Codable, Equatable, Sendable {
    public let host: TaskArtifactCleanupArtifact.Host
    public let volumeUUID: String
    public let before: UInt64
    public let after: UInt64
    public let measuredAt: Date

    public init(host: TaskArtifactCleanupArtifact.Host, volumeUUID: String, before: UInt64, after: UInt64) {
        self.host = host; self.volumeUUID = volumeUUID; self.before = before; self.after = after
        measuredAt = Date()
    }
}

public struct TaskArtifactCleanupObjectResult: Codable, Equatable, Sendable {
    public let artifactID: UUID
    public var phase: TaskArtifactCleanupPhase = .pending
    public var detail: String = "Taskannahme, Lieferung und ursprünglicher Sessionabschluss stehen aus."
    public var space: TaskArtifactCleanupSpace?
    public var updatedAt = Date()
    public var history: [TaskArtifactCleanupObjectHistory] = []

    public init(artifactID: UUID) {
        self.artifactID = artifactID
    }
}

public struct TaskArtifactCleanupObjectHistory: Codable, Equatable, Sendable {
    public let phase: TaskArtifactCleanupPhase
    public let detail: String
    public let at: Date

    public init(_ result: TaskArtifactCleanupObjectResult) {
        phase = result.phase; detail = result.detail; at = result.updatedAt
    }
}

public struct TaskArtifactCleanupReceipt: Codable, Equatable, Sendable {
    public let manifest: TaskArtifactCleanupManifest
    public let registeredAt: TimeInterval
    public var revision: UInt64 = 0
    public var objects: [TaskArtifactCleanupObjectResult]

    public var needsWork: Bool {
        objects.contains { [.pending, .executing, .unknown].contains($0.phase) }
    }
}

public enum TaskArtifactCleanupError: String, Error, LocalizedError, Sendable {
    case invalid = "CLEANUP_INVALID: ungültige ursprüngliche Task-/Artefaktbindung."
    case conflict = "CLEANUP_CONFLICT: dieselbe Taskidentität besitzt einen anderen unveränderlichen Auftrag."
    case busy = "CLEANUP_BUSY: Originalauftrag wird gerade bearbeitet."
    case stale = "CLEANUP_STALE: ursprüngliche Abnahme-/Liefer-/Sessionbindung hat sich geändert."
    case unknown = "CLEANUP_UNKNOWN: Wirkung ungeklärt; nur Postcondition abgleichen, nicht erneut löschen."
    public var errorDescription: String? {
        rawValue
    }
}

/// A finished worker's buildHost-run workbenches: `~/buildHost/builds/*` whose `.buildHost-source` names exactly its
/// worktree. They are a rebuildable cache, so they go when the delegation ends instead of waiting hours for the
/// janitor; a running buildHost-run (its lock), a process, an open handle or a keep marker keeps them.
public enum BuildHostWorkbenchRetirement {
    public struct Result: Codable, Equatable, Sendable {
        public let name: String
        public let removed: Bool
        public let detail: String
    }

    public struct Report: Codable, Equatable, Sendable {
        public var results: [Result] = []
        public var detail: String?
        public var freeBytes: UInt64?

        public init(results: [Result] = [], detail: String? = nil, freeBytes: UInt64? = nil) {
            self.results = results; self.detail = detail; self.freeBytes = freeBytes
        }

        public var summary: String {
            let removed = results.filter(\.removed).map(\.name)
            let kept = results.filter { !$0.removed }.map { "\($0.name) (\($0.detail))" }
            return [
                detail, removed.isEmpty ? nil : "entfernt: " + removed.joined(separator: ", "),
                kept.isEmpty ? nil : "bleibt: " + kept.joined(separator: ", "),
                results.isEmpty && detail == nil ? "keine eigene Werkbank" : nil,
            ].compactMap(\.self).joined(separator: "; ")
        }
    }

    /// Only a finished worker's own Cockpit worktree: the main checkout's workbench is the project's shared one,
    /// and a reopened tile or a follow-up in the same worktree is still an active delegation.
    public static func eligible(worktree: String?, branch: String?, repository: String, owners: Int) -> Bool {
        guard let worktree, let branch, branch.hasPrefix("cockpit/"), owners == 0 else { return false }
        return URL(fileURLWithPath: worktree).standardizedFileURL != URL(fileURLWithPath: repository)
            .standardizedFileURL
    }
}
