import AutomationDomain
import CoreDomain
import Foundation

public enum ScheduledInstructionAuthorizationError: Error {
    case leaseBusy
    case invalidated
}

public extension SchedulingController {
    /// The SQL consumer rechecks this original run and lease in its own write transaction.
    func accountReserveExecutionGrant(_ run: ScheduledRun) async throws -> AccountReserveScheduleGrant {
        guard run.status == .sending, run.actionSnapshot.target == .orchestrator(projectID: nil) else {
            throw ScheduledInstructionAuthorizationError.invalidated
        }
        try await requireRunExecutionAuthorization(run)
        return .init(
            runID: run.id, runRevision: run.revision, scheduleRevision: run.scheduleRevision, ownerID: ownerID,
        )
    }

    /// The durable run is the dispatch grant. Renew its existing owner lease at each effect boundary.
    func requireRunExecutionAuthorization(_ run: ScheduledRun, now: Date = Date()) async throws {
        guard !Task.isCancelled,
              try await persistence.acquireSchedulerLease(
                  ownerID: ownerID, now: now, until: now.addingTimeInterval(90),
              ),
              let stored = try await persistence.scheduledRun(id: run.id), stored == run,
              stored.status == .sending,
              try await currentScheduleAuthorizes(run, now: now) else {
            throw AutomationStoreError.invalidInput("Der gespeicherte Lauf ist nicht mehr zur Ausführung freigegeben.")
        }
        try Task.checkCancellation()
    }

    /// Only an original child, freshly loaded from the instruction journal by the composition,
    /// can continue after the parent chat response. This never authorizes another model dispatch.
    func requireInstructionExecutionAuthorization(
        _ receipt: NativeInstructionReceipt, run: ScheduledRun, now: Date = Date(),
    ) async throws {
        try Task.checkCancellation()
        guard ScheduledOrchestratorInstruction.permitsExecution(receipt, run: run) else {
            throw ScheduledInstructionAuthorizationError.invalidated
        }
        guard try await persistence.acquireSchedulerLease(
            ownerID: ownerID, now: now, until: now.addingTimeInterval(90),
        ) else { throw ScheduledInstructionAuthorizationError.leaseBusy }
        guard let stored = try await persistence.scheduledRun(id: run.id), stored == run,
              try await currentScheduleAuthorizes(stored, now: now) else {
            throw ScheduledInstructionAuthorizationError.invalidated
        }
        try Task.checkCancellation()
    }

    /// Capture only a freshly authorized sending occurrence; the existing resume inbox retains it.
    func scheduledGoalResumeGrant(
        _ run: ScheduledRun, actionIndex: Int, backend: OrchestrationSessionIdentity,
        historyAccountID: AccountID, tokenBudget: Int64?,
    ) async throws -> ScheduledGoalResumeGrant {
        guard run.status == .sending, actionIndex >= 0,
              case let .orchestrator(projectID) = run.actionSnapshot.target,
              projectID == nil || projectID == backend.projectID else {
            throw ScheduledInstructionAuthorizationError.invalidated
        }
        try await requireRunExecutionAuthorization(run)
        return try .init(
            runID: run.id, scheduleID: run.scheduleID, scheduleRevision: run.scheduleRevision,
            actionIndex: actionIndex, parentRequestID: ScheduledOrchestratorInstruction.requestID(for: run),
            historyAccountID: historyAccountID, backendIdentity: backend, originalTokenBudget: tokenBudget,
        )
    }

    /// The caller freshly loads the grant from its original inbox request. No model dispatch is authorized.
    func requireGoalResumeExecutionAuthorization(_ grant: ScheduledGoalResumeGrant) async throws -> ScheduledRun {
        try Task.checkCancellation()
        try grant.validate()
        let now = Date()
        guard try await persistence.acquireSchedulerLease(
            ownerID: ownerID, now: now, until: now.addingTimeInterval(90),
        ) else { throw ScheduledInstructionAuthorizationError.leaseBusy }
        guard let run = try await persistence.scheduledRun(id: grant.runID),
              run.scheduleID == grant.scheduleID, run.scheduleRevision == grant.scheduleRevision,
              grant.parentRequestID == ScheduledOrchestratorInstruction.requestID(for: run),
              case let .orchestrator(projectID) = run.actionSnapshot.target,
              projectID == nil || projectID == grant.backendIdentity.projectID,
              resumeParentPermitsExecution(run), try await currentScheduleAuthorizes(run, now: now) else {
            throw ScheduledInstructionAuthorizationError.invalidated
        }
        try Task.checkCancellation()
        return run
    }

    private func resumeParentPermitsExecution(_ run: ScheduledRun) -> Bool {
        run
            .status == .sending ||
            ([.queued, .accepted, .working, .resultSubmitted, .deliveryUnknown].contains(run.status)
                && run.receiptID == ScheduledOrchestratorInstruction.requestID(for: run).uuidString)
    }

    private func currentScheduleAuthorizes(_ run: ScheduledRun, now: Date) async throws -> Bool {
        guard let action = try await persistence.schedule(id: run.scheduleID) else { return false }
        return action.revision == run.scheduleRevision
            && (action.authorityState == .sharp
                || (run.manualRequestID != nil && action.authorityState == .disarmed))
            && (action.status == .active || (run.manualRequestID != nil && action.status == .paused))
            && action.hasSameAuthorizedWork(as: run.actionSnapshot) && action.authority == run.actionSnapshot.authority
            && max(now, Date()) <= run.claimedAt.addingTimeInterval(Double(action.deliveryWindowSeconds))
    }
}
