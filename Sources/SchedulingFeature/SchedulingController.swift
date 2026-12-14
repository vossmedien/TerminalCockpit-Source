import AutomationDomain
import Foundation
import InboxFeature
import Observation

@MainActor
@Observable
public final class SchedulingController {
    public internal(set) var actions: [ScheduledAction] = []
    public internal(set) var runs: [ScheduledRun] = []
    public internal(set) var error: String?
    public internal(set) var hasLease = false
    /// False until the plans were read once: an empty `actions` before that proves no absence.
    public private(set) var hasLoadedActions = false
    public internal(set) var isRunning = false
    public var showsArchived = false
    /// Native control requests are consumed by this scheduler's existing cycle, never a second loop.
    @ObservationIgnored public var controlCycle: (@MainActor @Sendable () async -> Void)?
    @ObservationIgnored let persistence: any SchedulingPersistence
    @ObservationIgnored let executor: any ScheduledActionExecuting
    @ObservationIgnored let inbox: any InboxPersistence
    /// Told after this scheduler wrote an Inbox event, so a cached projection reads the store again.
    @ObservationIgnored public var inboxDidChange: @MainActor () -> Void = {}
    @ObservationIgnored let mailResolver: (any ScheduledMailResolving)?
    @ObservationIgnored let ownerID = UUID()
    @ObservationIgnored var loop: Task<Void, Never>?
    @ObservationIgnored var isTicking = false

    public init(
        persistence: any SchedulingPersistence, executor: any ScheduledActionExecuting,
        inbox: any InboxPersistence,
        mailResolver: (any ScheduledMailResolving)? = nil,
    ) {
        self.persistence = persistence
        self.executor = executor
        self.inbox = inbox
        self.mailResolver = mailResolver
    }

    public func start() {
        guard loop == nil else { return }
        isRunning = true
        loop = Task { [weak self] in
            // Abfrageschleife: Wecken höchstens alle 30 s; Ablösung wäre Wecken bei Planänderung bis zur nächsten Fälligkeit.
            while !Task.isCancelled {
                guard let self else { return }
                await tick(now: Date())
                let next = actions.compactMap(\.nextRunAt).filter { $0 > Date() }.min()
                let wait = max(0.25, min(30, next?.timeIntervalSinceNow ?? 30))
                do { try await Task.sleep(for: .seconds(wait)) } catch { break }
            }
        }
    }

    public func stop() {
        loop?.cancel()
        loop = nil
        isRunning = false
        hasLease = false
    }

    public func refresh() async throws {
        actions = try await persistence.schedules(includeArchived: showsArchived, limit: 200, offset: 0)
        hasLoadedActions = true
        runs = try await persistence.scheduledRuns(scheduleID: nil, unfinishedOnly: false, limit: 200)
    }

    public func save(_ input: ScheduledAction, expectedRevision: Int?) async {
        do {
            var action = try await renewingChangedWorkAuthority(input, expectedRevision: expectedRevision)
            try action.validate()
            action.revision = expectedRevision.map { $0 + 1 } ?? 0
            action.updatedAt = Date()
            action.nextRunAt = try action.next(after: Date().addingTimeInterval(-0.001))
            try await persistence.saveSchedule(action, expectedRevision: expectedRevision)
            try await refresh()
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    public func setStatus(_ status: ScheduledAction.Status, for action: ScheduledAction) async {
        var changed = action
        changed.status = status
        await save(changed, expectedRevision: action.revision)
    }

    /// The caller creates this request ID once and preserves it on a technical retry.
    public func runNow(_ action: ScheduledAction, requestID: UUID) async {
        do {
            guard action.status != .archived else { throw AutomationStoreError.notFound }
            let now = Date()
            guard try await persistence.acquireSchedulerLease(
                ownerID: ownerID, now: now, until: now.addingTimeInterval(90),
            ) else { throw AutomationStoreError.invalidInput("Ein anderer Cockpit-Prozess führt den Plan aus.") }
            let run = ScheduledRun(schedule: action, scheduledAt: now, manualRequestID: requestID, claimedAt: now)
            if let existing = try await persistence.scheduledRun(id: run.id) {
                guard existing.scheduleID == action.id, existing.scheduleRevision == action.revision,
                      existing.actionSnapshot.authority == action.authority,
                      existing.actionSnapshot.instruction == action.instruction,
                      existing.actionSnapshot.target == action.target
                else { throw AutomationStoreError.identityConflict }
                try await process(existing, now: now)
            } else if try await persistence.claimScheduledRun(run, advancingTo: action.nextRunAt, ownerID: ownerID) {
                try await process(run, now: now)
            } else {
                throw AutomationStoreError.invalidInput(
                    "Der Plan wurde geändert, läuft bereits oder hat sein Ausführungslimit erreicht.",
                )
            }
            try await refresh()
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    public func skipNext(_ action: ScheduledAction) async {
        guard let due = action.nextRunAt else { return }
        do {
            var changed = action
            changed.revision += 1
            changed.nextRunAt = try changed.next(after: due)
            changed.updatedAt = Date()
            try await persistence.saveSchedule(changed, expectedRevision: action.revision)
            try await refresh()
        } catch { self.error = error.localizedDescription }
    }

    public func tick(now: Date) async {
        guard !isTicking else { return }
        isTicking = true
        defer { isTicking = false }
        await controlCycle?()
        do {
            hasLease = try await persistence.acquireSchedulerLease(
                ownerID: ownerID, now: now, until: now.addingTimeInterval(90),
            )
            if hasLease {
                try await reconcilePending(now: now)
                for action in try await persistence.dueSchedules(at: now, limit: 20) {
                    try await claim(action, now: now)
                }
            }
            try await refresh()
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}
