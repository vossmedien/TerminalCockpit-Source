import CoreDomain
import Foundation

public struct OrchestrationTurnResponse: Equatable, Sendable {
    public let text: String?
    public let isComplete: Bool

    public init(text: String?, isComplete: Bool) {
        self.text = text
        self.isComplete = isComplete
    }
}

/// Reads what a session answered in the turn a Cockpit delivery started.
public protocol OrchestrationTurnResponseReading: Sendable {
    /// `marker` is text of the delivered message; the reply is what the session wrote after it,
    /// even when the message was steered into a long-running goal turn.
    func turnResponse(for context: OrchestrationSessionContext, turnID: String, marker: String) async throws
        -> OrchestrationTurnResponse?
}

public extension OrchestrationController {
    static let retainedResolvedDecisions = 150
    nonisolated static let responseWindow: TimeInterval = 6 * 60 * 60

    /// Fetches replies for recently delivered messages until their turn completed.
    /// Slot contract (TC#81): the main actor copies journal and reply times (copy-on-write); the duplicate
    /// scan over every stored reply and the selection run off it; the main actor applies only what changed.
    /// Each reply is matched again by its action ID, as before across the reads' awaits.
    func refreshResponses(now: Date = Date()) async {
        guard let reader = runtime as? any OrchestrationTurnResponseReading else { return }
        let journal = state.journal, completedAt = userAnswers.replyCompletedAt
        let plan = await Task.detached(priority: .utility) {
            Self.responsePlan(journal: journal, completedAt: completedAt, now: now)
        }.value
        // A time written meanwhile is newer than the one read and stays.
        for (actionID, date) in plan.expired where userAnswers.replyCompletedAt[actionID] == date {
            userAnswers.replyCompletedAt[actionID] = nil
        }
        var changed = false
        for decision in plan.waiting {
            guard let turnID = decision.responseTurnID,
                  let context = currentContext(forSession: decision.target.sessionID),
                  let response = try? await reader.turnResponse(
                      for: context, turnID: turnID, marker: String(decision.proposal.prefix(80)),
                  ),
                  // The reply belongs to the turn it was read for; a decision re-delivered meanwhile waits for its own.
                  let index = state.journal.firstIndex(where: {
                      $0.actionID == decision.actionID && $0.responseTurnID == turnID
                  })
            else { continue }
            if state.journal[index].response != response.text || state.journal[index].responseComplete != response
                .isComplete {
                state.journal[index].response = response.text.map { String($0.prefix(6000)) }
                state.journal[index].responseComplete = response.isComplete
                if response.isComplete, userAnswers.replyCompletedAt[decision.actionID] == nil {
                    userAnswers.replyCompletedAt[decision.actionID] = now
                }
                changed = true
            }
        }
        if changed {
            try? await persist()
        }
    }
}

/// What one response refresh reads and which reply times leave the window; computed off the main actor.
struct OrchestrationResponsePlan: Sendable {
    /// The newest four delivered messages whose reply is unfinished or was borrowed from an earlier one.
    let waiting: [OrchestrationDecision]
    /// Reply completion times older than the response window, with the value they had when read.
    let expired: [UUID: Date]
}

extension OrchestrationController {
    nonisolated static func responsePlan(
        journal: [OrchestrationDecision], completedAt: [UUID: Date], now: Date,
    ) -> OrchestrationResponsePlan {
        let borrowed = borrowedResponseIDs(in: journal)
        let waiting = journal.filter {
            $0.responseTurnID != nil && ($0.responseComplete != true || borrowed.contains($0.actionID))
                && now.timeIntervalSince($0.updatedAt) < responseWindow
        }
        return OrchestrationResponsePlan(
            waiting: Array(waiting.suffix(4)),
            expired: completedAt.filter { now.timeIntervalSince($0.value) >= responseWindow },
        )
    }

    /// Replies identical to an earlier reply of the same session were taken from the previous
    /// message before the new one reached the turn; they are read again.
    nonisolated static func borrowedResponseIDs(in journal: [OrchestrationDecision]) -> Set<UUID> {
        var seen = Set<String>()
        var borrowed = Set<UUID>()
        for decision in journal.sorted(by: { $0.createdAt < $1.createdAt }) {
            guard let response = decision.response, !response.isEmpty else { continue }
            let key = "\(decision.target.sessionID.rawValue)|\(response)"
            if !seen.insert(key).inserted {
                borrowed.insert(decision.actionID)
            }
        }
        return borrowed
    }

    /// The live context of a session: the one its task currently points to, because contexts of
    /// earlier connections may linger with an outdated runtime identity.
    public func currentContext(forSession sessionID: SessionID) -> OrchestrationSessionContext? {
        if let identity = responsibleIdentity(forSession: sessionID), let context = contexts[identity] {
            return context
        }
        return contexts.first { $0.key.sessionID == sessionID }?.value
    }

    /// The responsible session of the first live task per session, built once per change of `state`:
    /// a scan of all tasks (up to 1 000, archived ones kept) per call, from loops that ask per session
    /// or workflow row, cost ~80 ms per iPhone snapshot (1711 sample).
    private func responsibleIdentity(forSession sessionID: SessionID) -> OrchestrationSessionIdentity? {
        let tasks = state.tasks // also registers the observation the scan made
        if let responsibleIdentities {
            return responsibleIdentities[sessionID]
        }
        var index: [SessionID: OrchestrationSessionIdentity] = [:]
        for task in tasks where !task.isArchived {
            if let identity = task.responsibleSession, index[identity.sessionID] == nil {
                index[identity.sessionID] = identity
            }
        }
        responsibleIdentities = index
        return index[sessionID]
    }

    /// Keeps every open decision and only the newest resolved ones, so the journal cannot grow
    /// without bound and the activity view stays fast.
    func trimJournal() {
        let resolved = state.journal.indices.filter { state.journal[$0].isResolvedForRetention }
        let excess = resolved.count - Self.retainedResolvedDecisions
        guard excess > 0 else { return }
        let removed = Set(resolved.prefix(excess).map { state.journal[$0].actionID })
        state.journal.removeAll { removed.contains($0.actionID) }
    }
}
