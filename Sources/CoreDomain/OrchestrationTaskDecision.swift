import Foundation

/// Whether a decision the coordinator recorded still asks the user. A decision is raised when an
/// assessment first judges it (`decisionRaisedAt`) or when its question is escalated
/// (`blocker.observedAt`). A turn of the user's own in the session after that answers it, whatever
/// the coordinator last said: a decision answered in the tile, in a dialog or from the iPhone kept
/// "Wartet auf dich" for hours because only the Cockpit's own reply path cleared it (CaeliCrawler,
/// 30.09.2026). The same rule holds for every runtime; each reports the user's turns its own way.
public extension OrchestrationTaskSnapshot {
    /// The coordinator's status or an escalated question names a decision of the user.
    var recordsUserDecision: Bool {
        status == .decisionRequired || blocker?.kind == .userDecision
    }

    /// When the recorded `decisionRequired` was raised. A snapshot stored before that time was kept
    /// falls back to the assessment that wrote it, the newest of its evidence.
    var decisionStatusRaisedAt: Date? {
        guard status == .decisionRequired else { return nil }
        return decisionRaisedAt ?? evidence.map(\.recordedAt).max()
    }

    /// The recorded `decisionRequired` still waits for the user. `userTurnAt` is a fresher reading
    /// of the session's last user turn than the one stored with the snapshot.
    func decisionAsksUser(userTurnAt: Date? = nil) -> Bool {
        status == .decisionRequired && !answered(since: decisionStatusRaisedAt, userTurnAt: userTurnAt)
    }

    /// The escalated question still waits for the user.
    func questionAsksUser(userTurnAt: Date? = nil) -> Bool {
        guard let blocker, blocker.kind == .userDecision else { return false }
        return !answered(since: blocker.observedAt, userTurnAt: userTurnAt)
    }

    /// Anything recorded still waits for the user: the decision status or the escalated question.
    func asksUser(userTurnAt: Date? = nil) -> Bool {
        decisionAsksUser(userTurnAt: userTurnAt) || questionAsksUser(userTurnAt: userTurnAt)
    }

    /// A decision is on record, but the user has written to the session since it was raised.
    func hasAnsweredDecision(userTurnAt: Date? = nil) -> Bool {
        recordsUserDecision && !asksUser(userTurnAt: userTurnAt)
    }

    /// An answered decision the coordinator has not judged again since the user's turn: the next
    /// assessment has to, and nothing may skip it.
    var awaitsDecisionReview: Bool {
        guard hasAnsweredDecision(), let turn = lastUserTurnAt else { return false }
        return (assessedAt ?? evidence.map(\.recordedAt).max() ?? .distantPast) < turn
    }

    /// The status as far as it still holds: after the user answered a decision nothing is known
    /// until the coordinator judged the session again.
    func currentStatus(userTurnAt: Date? = nil) -> OrchestrationTaskStatus {
        status == .decisionRequired && !decisionAsksUser(userTurnAt: userTurnAt) ? .unknown : status
    }

    /// A decision whose time is unknown is never taken as answered.
    private func answered(since raised: Date?, userTurnAt: Date?) -> Bool {
        guard let raised, let turn = [lastUserTurnAt, userTurnAt].compactMap(\.self).max() else { return false }
        return turn > raised
    }
}
