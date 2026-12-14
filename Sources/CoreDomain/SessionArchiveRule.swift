import Foundation

/// What the archive rule knows about one session; the app shell gathers it once per pass.
public struct SessionArchiveCandidate: Equatable, Sendable {
    /// The session has a tile and that tile is closed; a visible or missing tile is never archived.
    public var tileClosed: Bool
    public var processRunning: Bool
    /// A restore or reopen of the session is under way: its runtime state is not settled yet.
    public var restoring: Bool
    /// When the tile closed; required only while `SessionArchiveRule.delay` is above zero.
    public var closedAt: Date?
    /// A non-archived orchestration task or work package names the session.
    public var hasOpenTask: Bool
    public var hasOpenGoal: Bool
    /// A delegation it works for is not reported and released, or it has open workers of its own.
    public var hasOpenDelegation: Bool
    /// A question, permission, draft or input waiting for the session.
    public var hasOpenDialog: Bool
    /// A project lead, or a lead role the orchestration cannot resolve right now.
    public var isLead: Bool
    public var isOrchestrator: Bool
    public var isChat: Bool

    public init(
        tileClosed: Bool, processRunning: Bool = false, restoring: Bool = false, closedAt: Date? = nil,
        hasOpenTask: Bool = false, hasOpenGoal: Bool = false, hasOpenDelegation: Bool = false,
        hasOpenDialog: Bool = false, isLead: Bool = false, isOrchestrator: Bool = false, isChat: Bool = false,
    ) {
        self.tileClosed = tileClosed
        self.processRunning = processRunning
        self.restoring = restoring
        self.closedAt = closedAt
        self.hasOpenTask = hasOpenTask
        self.hasOpenGoal = hasOpenGoal
        self.hasOpenDelegation = hasOpenDelegation
        self.hasOpenDialog = hasOpenDialog
        self.isLead = isLead
        self.isOrchestrator = isOrchestrator
        self.isChat = isChat
    }
}

public enum SessionArchiveKeepReason: String, Equatable, Sendable, CaseIterable {
    case tileNotClosed
    case processRunning
    case restoring
    case lead
    case orchestrator
    case chat
    case openTask
    case openGoal
    case openDelegation
    case openDialog
    case closedTooRecently
}

public enum SessionArchiveDecision: Equatable, Sendable {
    case archive
    case keep(SessionArchiveKeepReason)
}

/// Which session leaves the Cockpit's hot session list (perf-1981 fix 3). The archive is reversible and
/// in memory only: the session, its closed tile and its history stay persisted, and reopening brings
/// it back. Deleting stays with the closed tile retention (7 days, user decision 12.11.2026).
public enum SessionArchiveRule {
    /// Archived as soon as the tile is closed and its process ended (decision 20.11.2026): 843 of 1075
    /// sessions were closed tiles younger than the 7-day retention and ran through every slot.
    public static let delay: TimeInterval = 0

    public static func decide(
        _ candidate: SessionArchiveCandidate, now: Date, delay: TimeInterval = delay,
    ) -> SessionArchiveDecision {
        if let reason = keepReason(candidate) {
            return .keep(reason)
        }
        guard delay > 0 else { return .archive }
        guard let closedAt = candidate.closedAt, now.timeIntervalSince(closedAt) >= delay else {
            return .keep(.closedTooRecently)
        }
        return .archive
    }

    private static func keepReason(_ candidate: SessionArchiveCandidate) -> SessionArchiveKeepReason? {
        let reasons: [(Bool, SessionArchiveKeepReason)] = [
            (!candidate.tileClosed, .tileNotClosed),
            (candidate.processRunning, .processRunning),
            (candidate.restoring, .restoring),
            (candidate.isLead, .lead),
            (candidate.isOrchestrator, .orchestrator),
            (candidate.isChat, .chat),
            (candidate.hasOpenTask, .openTask),
            (candidate.hasOpenGoal, .openGoal),
            (candidate.hasOpenDelegation, .openDelegation),
            (candidate.hasOpenDialog, .openDialog),
        ]
        return reasons.first { $0.0 }?.1
    }
}
