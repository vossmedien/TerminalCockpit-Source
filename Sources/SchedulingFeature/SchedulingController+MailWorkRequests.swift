import AutomationDomain
import Foundation

public extension SchedulingController {
    /// Preparing creates no run or worker. A stable editor intent can be retried without another plan.
    @discardableResult
    func prepareMailWorkRequest(_ request: MailWorkRequest, now: Date = Date()) async throws -> ScheduledAction {
        try request.validate()
        if let existing = try await persistence.schedule(id: request.requestID) {
            guard existing.mailWorkRequest == request else { throw AutomationStoreError.identityConflict }
            try await refresh()
            error = nil
            return existing
        }
        let action = ScheduledAction(
            id: request.requestID,
            title: String(("Mailauftrag: " + request.message.subject).prefix(200)),
            instruction: request.instruction, target: .project(request.projectID), rule: .once(now),
            mailSelection: .message(request.message.reference), mailWorkRequest: request,
            status: .paused, missedPolicy: .ask, startsAt: now, maximumRuns: 1,
            authority: .init(
                requestID: request.requestID,
                origin: .editor,
                instruction: request.instruction,
                createdAt: now,
            ),
            createdAt: now,
        )
        try action.validate()
        try await persistence.saveSchedule(action, expectedRevision: nil)
        try await refresh()
        error = nil
        return action
    }
}
