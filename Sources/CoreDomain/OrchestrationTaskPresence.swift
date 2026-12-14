import Foundation

/// Why a task left the default list after its session tile was closed or deleted (finding #24,
/// 18.10.2026: 219 of 229 tasks pointed at tiles that no longer existed). Unlike the confirmed
/// completion archive this one is reversible: unarchiving restores the task unchanged.
public struct OrchestrationOrphanArchive: Codable, Equatable, Sendable {
    public var reason: String
    /// Who archived it: `migration`, `tile-close`, `mcp` or `user`.
    public var actor: String
    public var archivedAt: Date

    public init(reason: String, actor: String, archivedAt: Date = Date()) {
        self.reason = reason
        self.actor = actor
        self.archivedAt = archivedAt
    }
}

/// An unfinished task whose tile closed was explicitly handed to the project lead. It stays in the
/// default list and is never archived as orphaned.
public struct OrchestrationTaskHandover: Codable, Equatable, Sendable {
    public var lead: OrchestrationSessionIdentity
    public var reason: String
    public var handedOverAt: Date

    public init(lead: OrchestrationSessionIdentity, reason: String, handedOverAt: Date = Date()) {
        self.lead = lead
        self.reason = reason
        self.handedOverAt = handedOverAt
    }
}

public enum OrchestrationTaskPresence: String, Codable, Equatable, Sendable {
    /// Its session has a visible tile or a running process, or it is the coordinator's.
    case live
    /// Its session is gone, but the project lead explicitly owns it.
    case handedOver
    /// Its session is gone and nobody owns it.
    case orphaned
    /// It never had a session (e.g. an unassigned document task).
    case unowned
    case archived
}

public extension OrchestrationTask {
    /// The session the task belongs to: a linked document session first, as in the portfolio.
    var owningSession: OrchestrationSessionIdentity? {
        workflow?.linkedSession ?? responsibleSession
    }

    /// `present`: sessions with a visible tile or a running process.
    func presence(present: Set<SessionID>, coordinatorThread: String?) -> OrchestrationTaskPresence {
        if isArchived {
            return .archived
        }
        guard let owner = owningSession else { return .unowned }
        if present.contains(owner.sessionID) || (owner.threadID != nil && owner.threadID == coordinatorThread) {
            return .live
        }
        return handover == nil ? .orphaned : .handedOver
    }
}
