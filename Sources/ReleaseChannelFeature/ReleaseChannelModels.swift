import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// The Cockpit-managed release channel of one Git project (ADR 0041): one lease, one queue of
/// integration-ready branches and at most one open collective candidate. The state lives beside the
/// repository's shared Git directory so every worktree, helper and build script sees the same record.
public struct ReleaseChannelState: Codable, Equatable, Sendable {
    public static let historyLimit = 60

    public var version = 1
    public var lease: ReleaseLease?
    public var queue: [ReleaseQueueEntry] = []
    /// The open or most recent candidate; a finished one stays visible until the next assembly.
    public var candidate: ReleaseCandidate?
    public var nextCandidateNumber = 1
    public var history: [ReleaseChannelEvent] = []

    public init() {}

    public func activeLease(at now: Date) -> ReleaseLease? {
        lease.flatMap { $0.expiresAt > now ? $0 : nil }
    }

    /// True while a candidate still binds queue entries: until it is delivered or rejected.
    public var hasOpenCandidate: Bool {
        candidate.map(\.phase.isOpen) ?? false
    }

    mutating func record(_ kind: String, actor: String, detail: String, at now: Date) {
        history.append(ReleaseChannelEvent(at: now, actor: actor, kind: kind, detail: detail))
        if history.count > Self.historyLimit {
            history.removeFirst(history.count - Self.historyLimit)
        }
    }
}

/// Exclusive release ownership. A lease ends at `expiresAt` unless its holder sends a heartbeat;
/// afterwards the next acquirer takes it over. The token binds build scripts to the holder's run.
public struct ReleaseLease: Codable, Equatable, Sendable {
    public var holder: String
    public var token: String
    public var acquiredAt: Date
    public var heartbeatAt: Date
    public var expiresAt: Date
    public var purpose: String?

    public init(holder: String, token: String, acquiredAt: Date, expiresAt: Date, purpose: String? = nil) {
        self.holder = holder
        self.token = token
        self.acquiredAt = acquiredAt
        heartbeatAt = acquiredAt
        self.expiresAt = expiresAt
        self.purpose = purpose
    }
}

public struct ReleaseQueueEntry: Codable, Equatable, Sendable, Identifiable {
    public enum Status: String, Codable, Sendable {
        case queued
        case inCandidate
    }

    public var id: String
    public var branch: String
    public var commit: String
    public var owner: String
    public var acceptedBy: String
    public var evidence: [String]
    public var submittedBy: String
    public var enqueuedAt: Date
    public var status: Status = .queued
    public var candidateID: String?
    /// Why the last candidate that contained this entry was rejected; the entry stays queued.
    public var lastRejection: String?
    /// The Cockpit's quick-gate result; it counts only while `gate.commit == commit` (TC#240). Optional,
    /// so a `state.json` without it still decodes and older readers ignore it.
    public var gate: ReleaseGateReceipt?
    /// Last non-conclusive gate attempt (running, Exit 75 infrastructure wait, or crash/abort) so the status
    /// never falls back to silent `pending` (TC#251). Optional for backward-compatible decoding.
    public var lastGateAttempt: ReleaseGateAttempt?

    public init(
        id: String, branch: String, commit: String, owner: String, acceptedBy: String, evidence: [String],
        submittedBy: String, enqueuedAt: Date,
    ) {
        self.id = id
        self.branch = branch
        self.commit = commit
        self.owner = owner
        self.acceptedBy = acceptedBy
        self.evidence = evidence
        self.submittedBy = submittedBy
        self.enqueuedAt = enqueuedAt
    }
}

public struct ReleaseCandidate: Codable, Equatable, Sendable, Identifiable {
    public enum Phase: String, Codable, Sendable {
        case assembling, frozen, building, built, rejected, delivered

        public var isOpen: Bool {
            [.assembling, .frozen, .building, .built].contains(self)
        }
    }

    public var id: String
    public var label: String
    public var branch: String
    public var baseRef: String
    public var baseCommit: String
    public var entryIDs: [String]
    public var phase: Phase
    public var createdBy: String
    public var createdAt: Date
    public var updatedAt: Date
    public var worktreePath: String?
    public var contentHead: String?
    public var contentTree: String?
    public var freezePath: String?
    public var reason: String?
    public var build: ReleaseBuildRecord?
    public var deliveredRevision: String?
    /// Queued entries this candidate left out because no green gate receipt binds their commit (TC#240).
    public var skipped: [ReleaseCandidateSkip]?

    public init(
        id: String, label: String, branch: String, baseRef: String, baseCommit: String, entryIDs: [String],
        createdBy: String, createdAt: Date,
    ) {
        self.id = id
        self.label = label
        self.branch = branch
        self.baseRef = baseRef
        self.baseCommit = baseCommit
        self.entryIDs = entryIDs
        phase = .assembling
        self.createdBy = createdBy
        self.createdAt = createdAt
        updatedAt = createdAt
    }
}

public struct ReleaseBuildRecord: Codable, Equatable, Sendable {
    public var command: String
    public var logPath: String
    public var startedAt: Date
    public var processID: Int32?
    /// Start of `processID` in seconds since 1970: with the PID it names one process, never a reused PID.
    public var processStart: Double?
    public var finishedAt: Date?
    public var exitStatus: Int32?
    /// HEAD and tree of the candidate worktree after the build: the revision the build proves.
    public var builtHead: String?
    public var builtTree: String?

    public init(command: String, logPath: String, startedAt: Date) {
        self.command = command
        self.logPath = logPath
        self.startedAt = startedAt
    }
}

public struct ReleaseChannelEvent: Codable, Equatable, Sendable {
    public var at: Date
    public var actor: String
    public var kind: String
    public var detail: String
}
