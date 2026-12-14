import AutomationDomain
import Foundation

/// The adapter owns atomic claims, optimistic revisions and the one-owner lease.
public protocol SchedulingPersistence: Sendable {
    func schedules(includeArchived: Bool, limit: Int, offset: Int) async throws -> [ScheduledAction]
    func schedule(id: UUID) async throws -> ScheduledAction?
    func saveSchedule(_ action: ScheduledAction, expectedRevision: Int?) async throws
    /// Revalidate the original caller synchronously inside the write transaction, after CAS.
    func saveSchedule(
        _ action: ScheduledAction, expectedRevision: Int?,
        authorize: @escaping @Sendable () throws -> Void,
    ) async throws
    func dueSchedules(at date: Date, limit: Int) async throws -> [ScheduledAction]
    func acquireSchedulerLease(ownerID: UUID, now: Date, until: Date) async throws -> Bool
    /// Unique intent plus payload identity, plan revision, next occurrence and non-overlap are one transaction.
    func claimScheduledRun(_ run: ScheduledRun, advancingTo: Date?, ownerID: UUID) async throws -> Bool
    /// Revalidate before the first write; a rejected grant must leave both plan and run unchanged.
    func claimScheduledRun(
        _ run: ScheduledRun, advancingTo: Date?, ownerID: UUID,
        authorize: @escaping @Sendable () throws -> Void,
    ) async throws -> Bool
    func scheduledRuns(scheduleID: UUID?, unfinishedOnly: Bool, limit: Int) async throws -> [ScheduledRun]
    func scheduledRun(id: String) async throws -> ScheduledRun?
    func saveScheduledRun(_ run: ScheduledRun, expectedRevision: Int) async throws
}

public extension SchedulingPersistence {
    func saveSchedule(
        _: ScheduledAction, expectedRevision _: Int?,
        authorize _: @escaping @Sendable () throws -> Void,
    ) async throws {
        throw AutomationStoreError.invalidInput("Autorisierte Planänderungen werden nicht unterstützt.")
    }

    func claimScheduledRun(
        _: ScheduledRun, advancingTo _: Date?, ownerID _: UUID,
        authorize _: @escaping @Sendable () throws -> Void,
    ) async throws -> Bool {
        throw AutomationStoreError.invalidInput("Autorisierte Planstarts werden nicht unterstützt.")
    }
}

public protocol ScheduledActionExecuting: Sendable {
    /// Fresh state check before marking sending; never use a cached session name as identity.
    func readiness(for action: ScheduledAction, run: ScheduledRun) async -> ScheduledReadiness
    /// Called only after a durable sending intent. Errors may still mean unknown delivery.
    func deliver(_ action: ScheduledAction, run: ScheduledRun) async -> ScheduledDelivery
    /// Reconcile a prior receipt without resending its prompt.
    func reconcile(_ action: ScheduledAction, run: ScheduledRun) async -> ScheduledDelivery
}

public protocol ScheduledMailResolving: Sendable {
    /// Resolve once per run. Its exact source and bounded content are persisted before a send intent.
    func resolve(_ selection: ScheduledMailSelection) async throws -> MailMessageSnapshot
}

public enum ScheduledReadiness: Sendable {
    case ready
    case wait(String)
    case reject(String)
}

public enum ScheduledDelivery: Sendable {
    /// Durable native queue admission; no transport or native acceptance is implied.
    case queued(receiptID: String, workPackageIDs: [UUID])
    case accepted(receiptID: String, workPackageIDs: [UUID])
    case working(receiptID: String)
    case resultSubmitted(receiptID: String, detail: String)
    case verified(receiptID: String, detail: String)
    case waiting(String)
    case failed(String)
    case unknown(String, receiptID: String? = nil)
}
