import AutomationDomain
import Foundation

/// The composition rechecks the authenticated native source and exact target at every call.
public typealias ScheduleAgentAuthorization = @Sendable (ScheduledAction) throws -> Void

public extension SchedulingController {
    func createAgentSchedule(
        _ definition: SchedulingAgentDefinition, requestID: UUID,
        authorize: @escaping ScheduleAgentAuthorization,
    ) async throws -> ScheduledAction {
        try Task.checkCancellation()
        let action = try definition.action(requestID: requestID)
        try authorize(action)
        guard try action.next(after: Date().addingTimeInterval(-0.001)) != nil else {
            throw AutomationStoreError.invalidInput("Für diesen Plan liegt kein Termin in der Zukunft.")
        }
        return try await save(action, expectedRevision: nil, authorize: { try authorize(action) })
    }

    func updateAgentSchedule(
        id: UUID, expectedRevision: Int, authorityID: UUID,
        definition: SchedulingAgentDefinition, requestID: UUID,
        authorize: @escaping ScheduleAgentAuthorization,
    ) async throws -> ScheduledAction {
        let original = try await agentSchedule(
            id: id, expectedRevision: expectedRevision, authorityID: authorityID, authorize: authorize,
        )
        guard requestID != original.authority.requestID else { throw AutomationStoreError.identityConflict }
        let changed = try definition.action(requestID: requestID, replacing: original)
        try authorize(changed)
        return try await save(
            changed, expectedRevision: expectedRevision, authorityRequestID: requestID,
            authorize: { try authorize(original); try authorize(changed) },
        )
    }

    /// Cancel maps to archived; already dispatched effects retain their actual reconciliation state.
    func setAgentScheduleStatus(
        _ status: ScheduledAction.Status, id: UUID, expectedRevision: Int, authorityID: UUID,
        authorize: @escaping ScheduleAgentAuthorization,
    ) async throws -> ScheduledAction {
        guard [.active, .paused, .archived].contains(status) else {
            throw AutomationStoreError.invalidInput("Ungültige öffentliche Planstatusänderung.")
        }
        let original = try await agentSchedule(
            id: id, expectedRevision: expectedRevision, authorityID: authorityID, authorize: authorize,
        )
        return try await setStatus(status, for: original, authorize: { try authorize(original) })
    }

    /// Only the original Scheduler claims this request. A retry reads its existing run, including unknown.
    func runAgentScheduleOnce(
        id: UUID, expectedRevision: Int, authorityID: UUID, requestID: UUID,
        authorize: @escaping ScheduleAgentAuthorization,
    ) async throws -> ScheduledRun {
        let original = try await agentSchedule(
            id: id, expectedRevision: expectedRevision, authorityID: authorityID, authorize: authorize,
        )
        return try await runNow(original, requestID: requestID, authorize: { try authorize(original) })
    }

    func agentSchedule(
        id: UUID, expectedRevision: Int, authorityID: UUID,
        authorize: @escaping ScheduleAgentAuthorization,
    ) async throws -> ScheduledAction {
        try Task.checkCancellation()
        guard let action = try await persistence.schedule(id: id) else { throw AutomationStoreError.notFound }
        try authorize(action)
        guard expectedRevision >= 0, action.revision == expectedRevision,
              action.authority.requestID == authorityID else { throw AutomationStoreError.identityConflict }
        try Task.checkCancellation()
        return action
    }
}
