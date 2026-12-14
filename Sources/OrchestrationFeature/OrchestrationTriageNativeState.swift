import CoreDomain
import Foundation

/// Native runtime metadata, independent of terminal wording and model confidence.
public struct OrchestrationTriageNativeState: Equatable, Sendable {
    public enum Activity: String, Sendable {
        case active, idle, waitingOnApproval, waitingOnUserInput, systemError, unavailable
    }

    public enum Goal: String, Sendable {
        case active, paused, blocked, complete, unavailable
    }

    public let activity: Activity
    public let goal: Goal
    public let activeTurnID: String?
    public let questionOccurrenceID: String?
    public let sourceRevision: String

    public init(_ snapshot: OrchestrationRuntimeSnapshot) {
        activity = Activity(rawValue: snapshot.status) ?? .unavailable
        goal = snapshot.goalStatus.flatMap(Goal.init(rawValue:)) ?? .unavailable
        activeTurnID = snapshot.activeTurnID
        questionOccurrenceID = snapshot.questionOccurrenceID
        sourceRevision = snapshot.revision
    }

    /// These native boundaries need a coordinator, not a semantic skip verdict. In particular,
    /// complete is never accepted as evidence that the user's full goal has been delivered.
    public var requiresAssessment: Bool {
        questionOccurrenceID != nil
            || [.waitingOnApproval, .waitingOnUserInput, .systemError, .unavailable].contains(activity)
            || [.paused, .blocked, .complete].contains(goal)
    }
}

extension OrchestrationController {
    func mayApplyTriage(
        _ owners: [OrchestrationTask], changed: [OrchestrationTaskID: OrchestrationRuntimeSnapshot],
        generation expected: Int,
    ) -> Bool {
        guard generation == expected, workAllowed(), !isPaused, !Task.isCancelled,
              owners.count == changed.count else { return false }
        return owners.allSatisfy { owner in
            changed[owner.id]?.identity == owner.responsibleSession && state.tasks.contains {
                $0.id == owner.id && !$0.isArchived && $0.responsibleSession == owner.responsibleSession
                    && $0.instructionRevision == owner.instructionRevision
                    && $0.snapshot.revision == owner.snapshot.revision
            }
        }
    }
}
