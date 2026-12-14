import CoreDomain
import Foundation

/// The honest state of a timeline conversation: what the user can expect next. A session that
/// has not answered for a long time is reported as silent instead of "working" forever.
enum OrchestrationThreadStatus: Equatable {
    /// A proposal waits for the user's decision.
    case needsDecision
    /// Delivered; the session's answer is expected. `since` is when it was delivered.
    case awaitingAnswer(since: Date)
    /// Delivered long ago and the session never answered.
    case noAnswer(since: Date)
    /// The orchestrator is answering a question about this entry.
    case orchestratorAnswering
    /// Answered or with proven effect: nothing is open.
    case done
    case dismissed
    /// Replaced by a newer state of the session before it took effect.
    case superseded
    case failed
    /// An observation without anything to do.
    case informational

    /// After this long without an answer the spinner stops and the entry says so.
    static let answerTimeout: TimeInterval = 20 * 60

    static func of(_ thread: OrchestrationFeedThread, now: Date = Date()) -> Self {
        if let last = thread.chat.last, last.role == .user,
           thread.replies.allSatisfy({ $0.createdAt <= last.createdAt }) {
            return now.timeIntervalSince(last.createdAt) > answerTimeout
                ? .noAnswer(since: last.createdAt) : .orchestratorAnswering
        }
        let latest = thread.replies.last ?? thread.root
        if latest.response != nil, latest.responseComplete == true {
            return .done
        }
        switch latest.deliveryState {
        case .proposed:
            return .needsDecision
        case .failed, .unknown:
            return .failed
        case .cancelled:
            return .dismissed
        case .superseded:
            return .superseded
        case .notRequested:
            return thread.replies.isEmpty ? .informational : .done
        case .preparingDelivery, .sending, .accepted, .effective:
            return deliveredState(latest, now: now)
        }
    }

    private static func deliveredState(_ decision: OrchestrationDecision, now: Date) -> Self {
        if decision.responseComplete == true || decision.deliveryState == .effective {
            return .done
        }
        let since = decision.createdAt
        if decision.response == nil, decision.responseTurnID == nil, decision.deliveryState == .accepted,
           decision.actionKind != .userReply {
            // Accepted without a turn to watch: the session took it; there is no answer to wait for.
            return .done
        }
        return now.timeIntervalSince(since) > answerTimeout ? .noAnswer(since: since) : .awaitingAnswer(since: since)
    }

    var isOpen: Bool {
        switch self {
        case .needsDecision, .awaitingAnswer, .orchestratorAnswering: true
        default: false
        }
    }
}
