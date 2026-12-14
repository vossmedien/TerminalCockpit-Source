import CoreDomain
import Foundation

/// Who answers a supervised session's question while a message of the coordinator's would go to it.
public enum OrchestrationDeliveryHold: Equatable, Sendable {
    /// The user answers it: answered, on its way from card, banner or iPhone, or waiting to be sent again.
    case user
    /// YOLO confirms it.
    case automatic
}

/// The user's answers to the sessions' own questions, typed into the session from card, banner or
/// iPhone. The coordinator learns of them only here: they write no journal entry.
struct OrchestrationUserAnswers {
    /// When the user last answered each task's session.
    var answeredAt: [OrchestrationTaskID: Date] = [:]
    /// When the running or last assessment round began; its findings predate a later answer.
    var roundStartedAt: Date?
    /// Deliveries whose reply ended on a question the user then answered in the session.
    var answeredReplies = Set<UUID>()
    /// When each delivery's reply was first read complete; a later journal update moves `updatedAt`.
    var replyCompletedAt: [UUID: Date] = [:]

    /// The user answered the task's session after the round that found this began.
    func answeredSinceRound(_ taskID: OrchestrationTaskID) -> Bool {
        guard let answered = answeredAt[taskID] else { return false }
        return answered >= (roundStartedAt ?? .distantPast)
    }
}

/// A supervised session's question goes to the coordinator at once and to the user a few seconds
/// later; whoever answers first answers it. The coordinator's message is not delivered while the user
/// or YOLO answers (`deliveryHold`), and the app does not type the user's answer on top of a coordinator
/// message that reached the session after the question (`coordinatorReached`).
public extension OrchestrationController {
    /// A delivery to the session is under way, from the first check to its receipt.
    func isDelivering(to sessionID: SessionID) -> Bool {
        delivering.contains { $0.sessionID == sessionID }
    }

    /// The user (or YOLO) answered the session's own question in the session. The coordinator's
    /// escalation of it and the question its reply to a Cockpit message ended on are answered with it,
    /// and a round that began before this answer does not raise the question again (a second card and
    /// iPhone record whose answer went in as a second answer, 30.09.2026).
    func noteUserAnswered(sessionID: SessionID, at date: Date = Date()) {
        let latest = latestDecisionsByTask
        for index in state.tasks.indices where !state.tasks[index].isArchived
            && state.tasks[index].responsibleSession?.sessionID == sessionID {
            let taskID = state.tasks[index].id
            userAnswers.answeredAt[taskID] = date
            if let reply = latest[taskID], reply.responseTurnID != nil {
                userAnswers.answeredReplies.insert(reply.actionID)
            }
            if state.tasks[index].snapshot.blocker?.kind == .userDecision {
                state.tasks[index].snapshot.blocker = nil
            }
        }
    }
}

extension OrchestrationController {
    /// Checked with the permission before every step of a delivery the user did not start, the last one
    /// right before sending. The user's own reply through the coordinator is theirs and goes.
    func holdForUser(_ decision: OrchestrationDecision, userInitiated: Bool) throws {
        guard !userInitiated, decision.actionKind != .userReply,
              let hold = deliveryHold?(decision.target.sessionID)
        else { return }
        let who = hold == .user ? "the user" : "YOLO"
        OrchestrationLog.logger.notice("coordinator message held: \(who, privacy: .public) answers the question")
        throw hold == .user ? OrchestrationError.answeredByUser : OrchestrationError.answeredAutomatically
    }
}
