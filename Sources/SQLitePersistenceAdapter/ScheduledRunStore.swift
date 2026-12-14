import AutomationDomain
import CoreDomain
import Foundation

struct ScheduledRunStore {
    let connection: SQLiteConnection

    func run(id: String) throws -> ScheduledRun? {
        let statement = try connection.prepare("SELECT payload FROM cockpit_scheduled_runs WHERE id=?")
        try statement.bind(id, at: 1)
        guard try statement.next() else { return nil }
        return try AutomationPayload.decode(ScheduledRun.self, statement.text(at: 0))
    }

    func runs(scheduleID: UUID?, unfinishedOnly: Bool, limit: Int) throws -> [ScheduledRun] {
        let statement = try connection.prepare("""
        SELECT payload FROM cockpit_scheduled_runs WHERE (? IS NULL OR schedule_id=?)
        AND (? = 0 OR status NOT IN ('verified', 'missed', 'failed', 'cancelled'))
        ORDER BY CASE WHEN ? = 1 THEN updated_at ELSE -updated_at END, id LIMIT ?
        """)
        try statement.bind(scheduleID?.uuidString, at: 1)
        try statement.bind(scheduleID?.uuidString, at: 2)
        try statement.bind(unfinishedOnly ? 1 : 0, at: 3)
        try statement.bind(unfinishedOnly ? 1 : 0, at: 4)
        try statement.bind(min(200, max(1, limit)), at: 5)
        var runs = [ScheduledRun]()
        while try statement
            .next() {
            try runs.append(AutomationPayload.decode(ScheduledRun.self, statement.text(at: 0)))
        }
        return runs
    }

    func save(_ run: ScheduledRun, expectedRevision: Int) throws {
        try connection.transaction {
            guard let old = try self.run(id: run.id) else { throw AutomationStoreError.notFound }
            try AutomationPayload.checkRevision(actual: old.revision, expected: expectedRevision, next: run.revision)
            guard old.actionSnapshot == run.actionSnapshot, old.scheduledAt == run.scheduledAt,
                  old.scheduleID == run.scheduleID, old.scheduleRevision == run.scheduleRevision,
                  old.manualRequestID == run.manualRequestID, old.claimedAt == run.claimedAt,
                  old.receiptID == nil || old.receiptID == run.receiptID,
                  old.resolvedMail == nil || old.resolvedMail == run.resolvedMail,
                  ![.sending, .queued, .deliveryUnknown, .accepted, .working, .resultSubmitted].contains(old.status)
                  || old.resolvedMail == run.resolvedMail,
                  !old.status.isTerminal || old.status == run.status,
                  ![.sending, .queued, .deliveryUnknown, .accepted, .working, .resultSubmitted].contains(old.status)
                  || ![.claimed, .waiting].contains(run.status) else {
                throw AutomationStoreError.identityConflict
            }
            try write(run)
        }
    }

    func write(_ run: ScheduledRun) throws {
        let statement = try connection.prepare("""
        INSERT INTO cockpit_scheduled_runs VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET status=excluded.status, updated_at=excluded.updated_at,
        revision=excluded.revision, payload=excluded.payload
        """)
        try statement.bind(run.id, at: 1)
        try statement.bind(run.scheduleID.uuidString, at: 2)
        try statement.bind(run.scheduleRevision, at: 3)
        try statement.bind(run.status.rawValue, at: 4)
        try statement.bind(run.scheduledAt.timeIntervalSince1970, at: 5)
        try statement.bind(run.updatedAt.timeIntervalSince1970, at: 6)
        try statement.bind(run.revision, at: 7)
        try statement.bind(AutomationPayload.encode(run), at: 8)
        try statement.run()
    }

    func claim(
        _ run: ScheduledRun, advancingTo next: Date?, ownerID: UUID,
        authorize: (@Sendable () throws -> Void)? = nil,
    ) throws -> Bool {
        try run.validateClaim()
        return try connection.transaction {
            if let old = try self.run(id: run.id) {
                guard old.scheduleID == run.scheduleID, old.scheduleRevision == run.scheduleRevision,
                      old.manualRequestID == run.manualRequestID,
                      old.actionSnapshot == run.actionSnapshot,
                      run.manualRequestID != nil || old.scheduledAt == run.scheduledAt else {
                    throw AutomationStoreError.identityConflict
                }
                return false
            }
            guard try ownsLease(ownerID, now: run.claimedAt) else { return false }
            let plans = ScheduleStore(connection: connection)
            guard var action = try plans.action(id: run.scheduleID), action.revision == run.scheduleRevision,
                  action == run.actionSnapshot, action.status != .archived, action.status != .completed,
                  action.maximumRuns.map({ action.claimedRunCount < $0 }) ?? true,
                  run.manualRequestID != nil || action.status == .active,
                  try runs(scheduleID: action.id, unfinishedOnly: true, limit: 1).isEmpty else { return false }
            if run.manualRequestID == nil {
                guard try validOccurrence(run, action: action, advancingTo: next) else { return false }
                action.nextRunAt = next
            }
            if !run.status.isTerminal {
                action.claimedRunCount += 1
            }
            if action.maximumRuns.map({ action.claimedRunCount >= $0 }) == true {
                action.nextRunAt = nil
            }
            action.updatedAt = run.claimedAt
            return try writeClaim(run, action: action, ownerID: ownerID, authorize: authorize)
        }
    }

    /// Remains inside the original claim transaction, immediately before its first write.
    private func writeClaim(
        _ run: ScheduledRun, action: ScheduledAction, ownerID: UUID,
        authorize: (@Sendable () throws -> Void)?,
    ) throws -> Bool {
        if let authorize {
            try Task.checkCancellation()
            try authorize()
            // Authorized effects use wall-clock expiry; existing local occurrence clocks remain valid.
            guard try ownsLease(ownerID, now: Date()) else { return false }
        }
        try ScheduleStore(connection: connection).writeAction(action)
        try write(run)
        return true
    }

    private func validOccurrence(_ run: ScheduledRun, action: ScheduledAction, advancingTo next: Date?) throws -> Bool {
        guard let due = action.nextRunAt, due <= run.claimedAt else { return false }
        let late = run.claimedAt.timeIntervalSince(due) > Double(action.deliveryWindowSeconds)
        var expectedDate = due
        var expectedStatus = ScheduledRun.Status.claimed
        if late {
            if action.missedPolicy == .latestOnce {
                expectedDate = try action.rule.latest(
                    onOrBefore: min(run.claimedAt, action.endsAt ?? run.claimedAt),
                    notBefore: action.startsAt,
                    timeZoneID: action.timeZoneID,
                ) ?? due
            } else {
                expectedStatus = .missed
            }
        }
        let expectedNext = try action.next(after: max(run.claimedAt, expectedDate))
        return run.scheduledAt == expectedDate && run.status == expectedStatus && next == expectedNext
    }

    /// Called inside the reserve write transaction, after its final synchronous authorization.
    func requireAccountReserveGrant(_ grant: AccountReserveScheduleGrant, now: Date) throws {
        guard let stored = try run(id: grant.runID), stored.revision == grant.runRevision,
              stored.scheduleRevision == grant.scheduleRevision, stored.status == .sending,
              stored.actionSnapshot.target == .orchestrator(projectID: nil),
              let action = try ScheduleStore(connection: connection).action(id: stored.scheduleID),
              action.revision == grant.scheduleRevision,
              action.status == .active || (stored.manualRequestID != nil && action.status == .paused),
              action.target == stored.actionSnapshot.target, action.authority == stored.actionSnapshot.authority,
              action.instruction == stored.actionSnapshot.instruction,
              action.execution == stored.actionSnapshot.execution,
              action.mailSelection == stored.actionSnapshot.mailSelection,
              action.mailWorkRequest == stored.actionSnapshot.mailWorkRequest,
              now <= stored.claimedAt.addingTimeInterval(Double(action.deliveryWindowSeconds)),
              try ownsLease(grant.ownerID, now: now) else {
            throw AutomationStoreError.invalidInput("Scheduled reserve authorization is no longer valid.")
        }
    }

    func ownsLease(_ ownerID: UUID, now: Date) throws -> Bool {
        let statement = try connection
            .prepare("SELECT owner, expires_at FROM cockpit_scheduler_lease WHERE singleton=1")
        guard try statement.next(), statement.text(at: 0) == ownerID.uuidString,
              let expiry = statement.double(at: 1) else { return false }
        return expiry > now.timeIntervalSince1970
    }
}
