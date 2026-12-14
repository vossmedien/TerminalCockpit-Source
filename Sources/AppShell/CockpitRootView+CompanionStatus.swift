import CompanionAPI
import CoreDomain
import Foundation

/// The iPhone's session status, from the one shared status (`SessionStatus`): older iPhones read
/// the fixed `status`, newer ones the exact `state` and what runs behind it.
enum CompanionStatusMapping {
    static func legacy(_ status: SessionStatus, asksApproval: Bool) -> CompanionSessionStatus {
        switch status {
        case .working, .subagents, .background: .working
        case .waiting: asksApproval ? .approval : .question
        case .failed, .unavailable, .limited, .blocked, .outOfCredit, .paused: .stalled
        case .ready, .done, .checking: .waiting
        case .stopped, .scopeStopped, .sleeping: .stopped
        case .resourceWaiting: .waiting
        case .resourceUnknown: .stalled
        }
    }

    static func state(_ status: SessionStatus) -> CompanionSessionState {
        switch status {
        case .working: .working
        case .subagents: .subagents
        case .background: .background
        case .checking: .checking
        case .unavailable: .unavailable
        case .waiting: .waiting
        case .ready, .done, .stopped, .failed, .scopeStopped, .sleeping, .resourceWaiting, .resourceUnknown:
            restingState(status)
        case .limited: .limited
        case .blocked, .outOfCredit: .blocked
        case .paused: .paused
        }
    }

    private static func restingState(_ status: SessionStatus) -> CompanionSessionState {
        if status == .ready {
            return .ready
        }
        if status == .done {
            return .done
        }
        switch status {
        case .stopped, .scopeStopped, .sleeping: return .stopped
        case .resourceWaiting: return .checking
        case .resourceUnknown: return .unavailable
        default: break
        }
        return .failed
    }

    /// The exact state plus running subagents and background tasks; a count of none stays nil.
    static func describe(
        _ status: SessionStatus, signals: SessionStatus.Signals, in snapshot: inout CompanionSessionSnapshot,
    ) {
        var background = signals.backgroundTasks
        if case let .background(count) = status {
            background = max(background, count)
        }
        snapshot.state = state(status).rawValue
        snapshot.subagents = signals.activeSubagents > 0 ? signals.activeSubagents : nil
        snapshot.backgroundTasks = background > 0 ? background : nil
    }
}
