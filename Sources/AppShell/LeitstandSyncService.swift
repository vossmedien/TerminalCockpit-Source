import CoreDomain
import Foundation
import LeitstandFeature
import PersistenceAPI

/// Schedules and gates web dashboard row projections (ADR 0064 point 3) off `CockpitRootView`.
/// Skips projections when no demanded area's inputs changed and the minute KPI tick is not due.
@MainActor
final class LeitstandSyncService {
    struct InputRevisions: Equatable {
        var factsRevision: Int
        var questionRevision: Int
        var boardRevision: Int
        var orchestrationRevision: Int
        var usageRevision: Int
        var statusRevision: Int
        var completionRevision: Int
    }

    struct Dependencies {
        var isOpen: @MainActor () -> Bool
        var demandedAreas: @MainActor () -> Set<LeitstandArea>
        var history: @MainActor () -> LeitstandHistoryMemory
        var setHistory: @MainActor (LeitstandHistoryMemory) -> Void
        var reconcile: @MainActor () async -> Void
        var publish: @MainActor (LeitstandArea, [any LeitstandRow]) -> Void
        var sendKPI: @MainActor (LeitstandKPI) -> Void
        var sendEvent: @MainActor (LeitstandEvent) -> Void
        var releaseHistory: @MainActor () -> Void
        var revisions: @MainActor () -> InputRevisions
        var sessionPresentationFacts: @MainActor (Date) -> CockpitSessionPresentationFacts
        var canvasInput: @MainActor (CockpitSessionPresentationFacts) -> CanvasGraphInput
        var sessionRows: @MainActor (CanvasGraphInput, CockpitSessionPresentationFacts) -> [LeitstandSessionRow]
        var graphRow: @MainActor (CanvasGraphInput) -> LeitstandGraphRow
        var eventRows: @MainActor (CanvasGraphInput) -> [LeitstandEventRow]
        var questionRows: @MainActor (Date) -> [LeitstandQuestionRow]
        var boardRows: @MainActor (Date) -> [any LeitstandRow]
        var taskRows: @MainActor () -> [LeitstandTaskRow]
        var activityRows: @MainActor (CockpitSessionPresentationFacts) -> [LeitstandActivityRow]
        var usageRows: @MainActor (Date) -> [LeitstandUsageRow]
        var statusRow: @MainActor ([LeitstandSessionRow], Int, Int) -> LeitstandStatusRow
        var openEntries: @MainActor ([LeitstandQuestionRow], Date) -> (notices: [LeitstandNotice], open: Int)?
        var loadCompletions: @MainActor () async -> [WorkerCompletionRecord]?
        var workerProject: @MainActor (SessionID) -> String?
        var completionsSentUntil: @MainActor () -> Double? = {
            UserDefaults.cockpit.object(forKey: LeitstandSyncService.completionsSentUntilKey) as? Double
        }

        var setCompletionsSentUntil: @MainActor (Double) -> Void = {
            UserDefaults.cockpit.set($0, forKey: LeitstandSyncService.completionsSentUntilKey)
        }

        /// Rows of the `deploys` area (TC#420): the read-only SSH probe of the VPS rollout log.
        var deployRows: @MainActor (Date) async -> [any LeitstandRow] = { _ in [] }
        var calendar: Calendar = .current
    }

    static let completionsSentUntilKey = "cockpit.leitstand.completions-sent-until"
    private static let instances = NSMapTable<CockpitWindowRegistry, LeitstandSyncService>.weakToStrongObjects()

    static func forWindow(_ registry: CockpitWindowRegistry) -> LeitstandSyncService {
        if let existing = instances.object(forKey: registry) {
            return existing
        }
        let created = LeitstandSyncService()
        instances.setObject(created, forKey: registry)
        return created
    }

    private(set) var lastRevisions: InputRevisions?
    private(set) var lastDemandedAreas: Set<LeitstandArea> = []
    private(set) var projectionCount = 0
    private var cachedSessions: [LeitstandSessionRow] = []
    private var cachedQuestions: [LeitstandQuestionRow] = []

    func resetGate() {
        lastRevisions = nil
        lastDemandedAreas = []
        cachedSessions = []
        cachedQuestions = []
    }

    func publish(now: Date = Date(), force: Bool = false, dependencies deps: Dependencies) async {
        let demanded = deps.demandedAreas()
        if !demanded.contains(.events) {
            deps.releaseHistory()
        }
        guard deps.isOpen() else {
            resetGate()
            return
        }
        let minute = now.timeIntervalSince(deps.history().lastKPI) >= 60
        guard minute || !demanded.isEmpty else { return }
        let revisions = deps.revisions()
        let plan = ProjectionPlan(
            demanded: demanded, previousDemanded: lastDemandedAreas,
            revisions: revisions, previousRevisions: lastRevisions, minute: minute, force: force,
        )
        guard plan.hasWork else { return }
        await executePlan(plan, now: now, revisions: revisions, dependencies: deps)
    }

    static func waitingCount(_ rows: [LeitstandQuestionRow]) -> Int {
        rows.count { $0.kind != .boardDecision && $0.kind != .pleaseCheck }
    }

    static func kpi(_ counts: LeitstandStatusRow.Counts, at now: Date) -> LeitstandKPI {
        let known = ["hungWorkers": counts.hungWorkers, "inWorkReleased": counts.inWorkReleased] // TC#421; nil ≠ 0
        return LeitstandKPI(at: now, values: [
            "waiting": Double(counts.waiting), "working": Double(counts.working), "ready": Double(counts.ready),
            "toCheck": Double(counts.toCheck), "doneToday": Double(counts.doneToday),
        ].merging(known.compactMapValues { $0.map(Double.init) }) { $1 })
    }
}

extension LeitstandSyncService {
    private struct ProjectionPlan {
        let sessions: Bool
        let questions: Bool
        let completions: Bool
        let board: Bool
        let tasks: Bool
        let activity: Bool
        let usage: Bool
        let status: Bool
        let deploys: Bool
        let minute: Bool
        let demanded: Set<LeitstandArea>

        var hasWork: Bool {
            sessions || questions || completions || board || tasks || activity || usage || status || deploys
        }

        init(
            demanded: Set<LeitstandArea>, previousDemanded: Set<LeitstandArea>,
            revisions: InputRevisions, previousRevisions: InputRevisions?, minute: Bool, force: Bool,
        ) {
            let fresh = force || previousRevisions == nil
            let newly = demanded.subtracting(previousDemanded)
            let factsChanged = fresh || revisions.factsRevision != previousRevisions?.factsRevision
            let questionsChanged = fresh || revisions.questionRevision != previousRevisions?.questionRevision
            let boardChanged = fresh || revisions.boardRevision != previousRevisions?.boardRevision
            let orchChanged = fresh || revisions.orchestrationRevision != previousRevisions?.orchestrationRevision
            sessions = minute || !newly.isDisjoint(with: [.status, .sessions, .graph, .events])
                || (!demanded.isDisjoint(with: [.sessions, .graph, .events, .status])
                    && (factsChanged || boardChanged || orchChanged))
            questions = minute || !newly.isDisjoint(with: [.status, .questions])
                || (!demanded.isDisjoint(with: [.questions, .status]) && (questionsChanged || boardChanged))
            completions = minute || (demanded.contains(.completions)
                && (fresh || newly.contains(.completions)
                    || revisions.completionRevision != previousRevisions?.completionRevision))
            board = demanded.contains(.board) && (boardChanged || newly.contains(.board))
            tasks = demanded.contains(.tasks) && (orchChanged || newly.contains(.tasks))
            activity = demanded.contains(.activity) && (factsChanged || newly.contains(.activity))
            usage = demanded.contains(.usage)
                && (fresh || newly.contains(.usage) || revisions.usageRevision != previousRevisions?.usageRevision)
            status = minute || (demanded.contains(.status)
                && (sessions || questions || completions || newly.contains(.status)
                    || revisions.statusRevision != previousRevisions?.statusRevision))
            // Only the hourly sample asks for it; one probe per demand, not per minute.
            deploys = demanded.contains(.deploys) && (fresh || newly.contains(.deploys))
            self.minute = minute
            self.demanded = demanded
        }
    }

    private func executePlan(
        _ plan: ProjectionPlan, now: Date, revisions: InputRevisions, dependencies deps: Dependencies,
    ) async {
        projectionCount += 1
        let facts = (plan.sessions || plan.activity) ? deps.sessionPresentationFacts(now) : nil
        if plan.sessions, let facts {
            cachedSessions = publishSessions(plan.demanded, facts: facts, now: now, dependencies: deps)
        }
        if plan.questions {
            cachedQuestions = publishQuestions(now: now, dependencies: deps)
        }
        if plan.completions {
            await publishCompletions(now: now, dependencies: deps)
        }
        if let facts, plan.activity {
            deps.publish(.activity, deps.activityRows(facts))
        }
        if plan.board {
            deps.publish(.board, deps.boardRows(now))
        }
        if plan.tasks {
            deps.publish(.tasks, deps.taskRows())
        }
        if plan.usage {
            deps.publish(.usage, deps.usageRows(now))
        }
        if plan.deploys {
            let rows = await deps.deployRows(now)
            deps.publish(.deploys, rows)
        }
        if plan.status {
            publishStatus(plan, now: now, dependencies: deps)
        }
        lastRevisions = revisions
        lastDemandedAreas = plan.demanded
    }

    private func publishStatus(_ plan: ProjectionPlan, now: Date, dependencies deps: Dependencies) {
        var history = deps.history()
        var status = deps.statusRow(cachedSessions, history.waiting, history.doneToday)
        let open = deps.openEntries(cachedQuestions, now)
        (status.notices, status.counts.open) = (open?.notices, open?.open)
        deps.publish(.status, [status])
        if plan.minute {
            history.lastKPI = now
            deps.setHistory(history)
            deps.sendKPI(Self.kpi(status.counts, at: now))
        }
    }

    private func publishSessions(
        _ demanded: Set<LeitstandArea>, facts: CockpitSessionPresentationFacts, now: Date,
        dependencies deps: Dependencies,
    ) -> [LeitstandSessionRow] {
        let input = deps.canvasInput(facts)
        let sessions = deps.sessionRows(input, facts)
        deps.publish(.sessions, sessions)
        if demanded.contains(.graph) {
            deps.publish(.graph, [deps.graphRow(input)])
        }
        if demanded.contains(.events) {
            deps.publish(.events, deps.eventRows(input))
        }
        noteWorkers(Set(input.workerLinks.keys), now: now, dependencies: deps)
        return sessions
    }

    private func publishQuestions(now: Date, dependencies deps: Dependencies) -> [LeitstandQuestionRow] {
        let questions = deps.questionRows(now)
        deps.publish(.questions, questions)
        noteQuestions(questions, now: now, dependencies: deps)
        var history = deps.history()
        history.waiting = Self.waitingCount(questions)
        deps.setHistory(history)
        return questions
    }
}
