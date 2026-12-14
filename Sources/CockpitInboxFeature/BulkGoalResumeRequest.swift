import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// One explicit sweep. The app freezes membership once; retries never select new sessions.
public struct BulkGoalResumeRequest: Codable, Equatable, Sendable {
    public let id: String
    public let externalAgentID: String?
    public let cwd: String
    public let preview: Bool

    public init(id: String, externalAgentID: String? = nil, cwd: String, preview: Bool = false) throws {
        guard let uuid = UUID(uuidString: id), cwd.hasPrefix("/"), cwd.utf8.count <= 4096,
              !cwd.contains(where: { $0.isNewline || $0 == "\0" }),
              externalAgentID.map(ExternalDelegationReceipt.isValidAgentID) ?? true else {
            throw SessionReopenInboxError.invalid("bulk_request")
        }
        self.id = uuid.uuidString.lowercased()
        self.externalAgentID = externalAgentID; self.cwd = cwd; self.preview = preview
    }
}

public enum BulkGoalResumePhase: String, Codable, Sendable {
    case queued, capturing, running, finished, unknown
}

public enum BulkGoalResumeOutcome: String, Codable, Sendable {
    case pending, preview, skipped, accepted, goalActive, refused, unknown

    public var isTerminal: Bool {
        ![Self.pending, .accepted].contains(self)
    }
}

/// Native goal identity uses the existing public thread/createdAt/objective binding. No goal set.
public struct BulkGoalResumeItem: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let projectID: String
    public let sessionID: String
    public let accountID: String
    public let historyAccountID: String
    public let threadID: String?
    public let cwd: String
    public var nativeState: String?
    public var observedAt: Date?
    public var tokenBudget: Int64?
    public var resume: SessionReopenRequest?
    public var reopen: SessionReopenRequest?
    public var outcome: BulkGoalResumeOutcome = .pending
    public var detail: String?
    public var nativeReceipt: SessionReopenReceipt?
    public var reopenReceipt: SessionReopenReceipt?

    public init(
        projectID: String, sessionID: String, accountID: String, historyAccountID: String,
        threadID: String?, cwd: String,
    ) {
        id = UUID().uuidString.lowercased()
        self.projectID = projectID; self.sessionID = sessionID; self.accountID = accountID
        self.historyAccountID = historyAccountID; self.threadID = threadID; self.cwd = cwd
    }

    public var awaitsChildOutcome: Bool {
        nativeReceipt != nil || reopenReceipt.map { [.queued, .opening].contains($0.phase) } == true
    }

    public mutating func finish(_ outcome: BulkGoalResumeOutcome, _ detail: String) {
        self.outcome = outcome; self.detail = detail
    }

    /// `opened` from the goal-resume inbox proves active Goal, not necessarily an active turn.
    public mutating func observe(_ receipt: SessionReopenReceipt) {
        nativeReceipt = receipt
        switch receipt.phase {
        case .queued, .opening: outcome = .accepted
        case .opened, .noOp: outcome = .goalActive
        case .refused: outcome = .refused
        case .unknown: outcome = .unknown
        }
        detail = receipt.detail ?? receipt.phase.rawValue
    }
}

public struct BulkGoalResumeReceipt: Codable, Equatable, Sendable {
    public let request: BulkGoalResumeRequest
    public var phase: BulkGoalResumePhase = .queued
    public let acceptedAt: Date
    public var updatedAt: Date
    public var snapshotStartedAt: Date?
    public var snapshotCompletedAt: Date?
    public var items: [BulkGoalResumeItem] = []
    public var detail: String?

    public init(request: BulkGoalResumeRequest) {
        self.request = request
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        acceptedAt = now; updatedAt = now
    }
}
