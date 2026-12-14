import AutomationDomain
import Foundation
import InboxFeature
import SchedulingFeature

extension SQLiteAppPersistence: InboxPersistence, SchedulingPersistence {
    public func inboxPage(_ query: InboxQuery) throws -> InboxPage {
        // Pollers ask the same time-independent pages every few seconds; one stat of the database
        // answers whether anything changed (1697: ~3 % app CPU re-reading unchanged pages).
        let stamp = try connection.changeStamp()
        if let page = inboxPages.page(for: query, stamp: stamp) {
            return page
        }
        let page = try InboxStore(connection: connection).page(query)
        inboxPages.store(page, for: query, stamp: stamp)
        return page
    }

    public func inboxItem(id: String) throws -> InboxItem? {
        try InboxStore(connection: connection).item(id: id)
    }

    public func upsertInboxEvent(_ event: InboxEvent, expectedRevision: Int?) throws {
        try InboxStore(connection: connection).upsert(event, expectedRevision: expectedRevision)
    }

    public func saveInboxDisposition(_ disposition: InboxDisposition, expectedRevision: Int) async throws {
        try InboxStore(connection: connection).save(disposition, expectedRevision: expectedRevision)
    }

    public func saveInboxDisposition(
        _ disposition: InboxDisposition, expectedRevision: Int, expectedEventRevision: Int,
    ) async throws {
        try InboxStore(connection: connection).save(
            disposition, expectedRevision: expectedRevision, expectedEventRevision: expectedEventRevision,
        )
    }

    public func saveInboxDisposition(
        _ disposition: InboxDisposition, expectedRevision: Int, expectedEventRevision: Int,
        authorize: @escaping @Sendable () throws -> Void,
    ) async throws {
        try authorize()
        try InboxStore(connection: connection).save(
            disposition, expectedRevision: expectedRevision, expectedEventRevision: expectedEventRevision,
        )
    }

    public func pruneInbox(before: Date) throws {
        try InboxStore(connection: connection).prune(before: before)
    }

    public func applyInboxHygiene(now: Date) throws -> InboxHygieneReport {
        try InboxStore(connection: connection).applyHygiene(now: now)
    }

    public func applyInboxHygiene(now: Date, context: InboxHygieneContext) async throws -> InboxHygieneReport {
        try InboxStore(connection: connection).applyHygiene(now: now, context: context)
    }

    public func inactivityCandidates(before: Date) throws -> [InboxItem] {
        try InboxStore(connection: connection).inactivityCandidates(before: before)
    }

    public func schedules(includeArchived: Bool, limit: Int, offset: Int) throws -> [ScheduledAction] {
        try ScheduleStore(connection: connection).actions(
            includeArchived: includeArchived,
            limit: limit,
            offset: offset,
        )
    }

    public func schedule(id: UUID) throws -> ScheduledAction? {
        try ScheduleStore(connection: connection).action(id: id)
    }

    public func saveSchedule(_ action: ScheduledAction, expectedRevision: Int?) throws {
        try ScheduleStore(connection: connection).save(action, expectedRevision: expectedRevision)
    }

    public func saveSchedule(
        _ action: ScheduledAction, expectedRevision: Int?,
        authorize: @escaping @Sendable () throws -> Void,
    ) async throws {
        try ScheduleStore(connection: connection).save(
            action, expectedRevision: expectedRevision, authorize: authorize,
        )
    }

    public func dueSchedules(at date: Date, limit: Int) throws -> [ScheduledAction] {
        try ScheduleStore(connection: connection).due(at: date, limit: limit)
    }

    public func acquireSchedulerLease(ownerID: UUID, now: Date, until: Date) throws -> Bool {
        try ScheduleStore(connection: connection).acquireLease(ownerID: ownerID, now: now, until: until)
    }

    public func claimScheduledRun(_ run: ScheduledRun, advancingTo: Date?, ownerID: UUID) throws -> Bool {
        try ScheduledRunStore(connection: connection).claim(run, advancingTo: advancingTo, ownerID: ownerID)
    }

    public func claimScheduledRun(
        _ run: ScheduledRun, advancingTo: Date?, ownerID: UUID,
        authorize: @escaping @Sendable () throws -> Void,
    ) async throws -> Bool {
        try ScheduledRunStore(connection: connection).claim(
            run, advancingTo: advancingTo, ownerID: ownerID, authorize: authorize,
        )
    }

    public func scheduledRuns(scheduleID: UUID?, unfinishedOnly: Bool, limit: Int) throws -> [ScheduledRun] {
        try ScheduledRunStore(connection: connection).runs(
            scheduleID: scheduleID,
            unfinishedOnly: unfinishedOnly,
            limit: limit,
        )
    }

    public func saveScheduledRun(_ run: ScheduledRun, expectedRevision: Int) throws {
        try ScheduledRunStore(connection: connection).save(run, expectedRevision: expectedRevision)
    }

    public func scheduledRun(id: String) throws -> ScheduledRun? {
        try ScheduledRunStore(connection: connection).run(id: id)
    }
}
