import AutomationDomain
import Foundation

/// A write may already have committed; callers must reconcile rather than repeat its effect.
public enum ScheduledMutationError: Error {
    case resultUnconfirmed
}

public extension SchedulingController {
    /// The composition supplies the original thread-safe pair/expiry/stop grant, never a cached verdict.
    func save(
        _ input: ScheduledAction, expectedRevision: Int?,
        authorityRequestID: UUID? = nil,
        authorize: @escaping @Sendable () throws -> Void,
    ) async throws -> ScheduledAction {
        try Task.checkCancellation()
        try authorize()
        guard expectedRevision != Int.max else {
            throw AutomationStoreError.invalidInput("Ungültige Folgerevision.")
        }
        var action = try await renewingChangedWorkAuthority(
            input, expectedRevision: expectedRevision, requestID: authorityRequestID,
        )
        action.revision = expectedRevision.map { $0 + 1 } ?? 0
        action.updatedAt = Date()
        action.nextRunAt = try action.next(after: action.updatedAt.addingTimeInterval(-0.001))
        try action.validate()
        try await persistence.saveSchedule(action, expectedRevision: expectedRevision, authorize: authorize)
        return try await confirmedScheduleMutation(action)
    }

    func setStatus(
        _ status: ScheduledAction.Status, for action: ScheduledAction,
        authorize: @escaping @Sendable () throws -> Void,
    ) async throws -> ScheduledAction {
        var changed = action
        changed.status = status
        return try await save(changed, expectedRevision: action.revision, authorize: authorize)
    }

    func skipNext(
        _ action: ScheduledAction, authorize: @escaping @Sendable () throws -> Void,
    ) async throws -> ScheduledAction {
        try Task.checkCancellation()
        try authorize()
        guard let due = action.nextRunAt, action.revision < Int.max else {
            throw AutomationStoreError.invalidInput("Der Plan hat keinen überspringbaren Termin.")
        }
        var changed = action
        changed.revision += 1
        changed.nextRunAt = try changed.next(after: due)
        changed.updatedAt = Date()
        try changed.validate()
        try await persistence.saveSchedule(changed, expectedRevision: action.revision, authorize: authorize)
        return try await confirmedScheduleMutation(changed)
    }

    /// Claims before using the existing dispatcher; the returned run is not native completion proof.
    func runNow(
        _ action: ScheduledAction, requestID: UUID,
        authorize: @escaping @Sendable () throws -> Void,
    ) async throws -> ScheduledRun {
        try Task.checkCancellation()
        try authorize()
        let now = Date()
        let run = ScheduledRun(schedule: action, scheduledAt: now, manualRequestID: requestID, claimedAt: now)
        if let existing = try await persistence.scheduledRun(id: run.id) {
            try authorize()
            guard Self.sameManualRequest(existing, action: action, requestID: requestID) else {
                throw AutomationStoreError.identityConflict
            }
            return existing
        }
        guard action.status == .active || action.status == .paused else { throw AutomationStoreError.notFound }
        try authorize()
        return try await claimManualMutation(run, authorize: authorize)
    }
}

private extension SchedulingController {
    func claimManualMutation(
        _ run: ScheduledRun, authorize: @escaping @Sendable () throws -> Void,
    ) async throws -> ScheduledRun {
        let now = Date()
        guard try await persistence.acquireSchedulerLease(
            ownerID: ownerID, now: now, until: now.addingTimeInterval(90),
        ) else { throw ScheduledInstructionAuthorizationError.leaseBusy }
        guard try await persistence.claimScheduledRun(
            run, advancingTo: run.actionSnapshot.nextRunAt, ownerID: ownerID, authorize: authorize,
        ) else {
            guard let existing = try await persistence.scheduledRun(id: run.id) else {
                throw AutomationStoreError.invalidInput(
                    "Der Plan wurde geändert, läuft bereits oder hat sein Ausführungslimit erreicht.",
                )
            }
            guard Self.sameManualRequest(existing, action: run.actionSnapshot, requestID: run.manualRequestID) else {
                throw AutomationStoreError.identityConflict
            }
            return existing
        }
        do {
            try await process(run, now: Date())
            return try await confirmedManualMutation(run)
        } catch { throw ScheduledMutationError.resultUnconfirmed }
    }

    func confirmedScheduleMutation(_ expected: ScheduledAction) async throws -> ScheduledAction {
        do {
            guard let stored = try await persistence.schedule(id: expected.id),
                  stored.claimedRunCount >= expected.claimedRunCount else {
                throw ScheduledMutationError.resultUnconfirmed
            }
            var confirmed = expected
            confirmed.claimedRunCount = stored.claimedRunCount
            if confirmed.maximumRuns.map({ confirmed.claimedRunCount >= $0 }) == true {
                confirmed.nextRunAt = nil
            }
            guard stored == confirmed else {
                throw ScheduledMutationError.resultUnconfirmed
            }
            try await refresh()
            error = nil
            return stored
        } catch { throw ScheduledMutationError.resultUnconfirmed }
    }

    func confirmedManualMutation(_ expected: ScheduledRun) async throws -> ScheduledRun {
        do {
            guard let stored = try await persistence.scheduledRun(id: expected.id),
                  Self.sameManualRequest(stored, action: expected.actionSnapshot, requestID: expected.manualRequestID)
            else {
                throw ScheduledMutationError.resultUnconfirmed
            }
            try await refresh()
            error = nil
            return stored
        } catch { throw ScheduledMutationError.resultUnconfirmed }
    }

    static func sameManualRequest(_ run: ScheduledRun, action: ScheduledAction, requestID: UUID?) -> Bool {
        guard run.scheduleID == action.id, run.scheduleRevision == action.revision,
              run.manualRequestID == requestID, requestID != nil else { return false }
        var original = action
        // Claims update these counters without editing the original plan revision or instruction.
        original.claimedRunCount = run.actionSnapshot.claimedRunCount
        original.nextRunAt = run.actionSnapshot.nextRunAt
        original.updatedAt = run.actionSnapshot.updatedAt
        return original == run.actionSnapshot
    }
}
