import CoreDomain
import Foundation
import LeitstandFeature
import PersistenceAPI

/// History events of the web dashboard (ADR 0064): completions, opened and answered questions and newly started
/// workers, each compared against `LeitstandHistoryMemory`; the first reading after a start sends nothing.
extension LeitstandSyncService {
    func publishCompletions(now: Date, dependencies deps: Dependencies) async {
        guard let records = await deps.loadCompletions(), deps.isOpen() else { return }
        var history = deps.history()
        let today = deps.calendar.startOfDay(for: now)
        history.doneToday = records.count { $0.closedAt >= today }
        deps.setHistory(history)
        if deps.demandedAreas().contains(.completions) {
            deps.publish(.completions, records.prefix(60).map(Self.completionRow))
        }
        let stored = deps.completionsSentUntil()
        let newest = records.map(\.closedAt.timeIntervalSince1970).max() ?? 0
        guard let stored else {
            deps.setCompletionsSentUntil(newest)
            return
        }
        guard newest > stored else { return }
        for record in records where record.closedAt.timeIntervalSince1970 > stored {
            deps.sendEvent(LeitstandEvent(
                at: record.closedAt, kind: .completion, project: record.project,
                sessionID: record.sessionID.map(CockpitRootView.leitstandID),
            ))
        }
        deps.setCompletionsSentUntil(newest)
    }

    func noteQuestions(_ rows: [LeitstandQuestionRow], now: Date, dependencies deps: Dependencies) {
        var history = deps.history()
        let current = Dictionary(
            rows.map { (
                $0.id,
                LeitstandHistoryMemory.Asked(at: $0.askedAt, project: $0.project, sessionID: $0.sessionID),
            ) },
            uniquingKeysWith: { first, _ in first },
        )
        let before = history.questions
        history.questions = current
        deps.setHistory(history)
        guard let before else { return }
        for (id, asked) in current where before[id] == nil {
            deps.sendEvent(LeitstandEvent(
                at: now, kind: .questionOpened, project: asked.project, sessionID: asked.sessionID,
            ))
        }
        for (id, asked) in before where current[id] == nil {
            deps.sendEvent(LeitstandEvent(
                at: now, kind: .questionAnswered, project: asked.project, sessionID: asked.sessionID,
                value: max(0, now.timeIntervalSince(asked.at)),
            ))
        }
    }

    func noteWorkers(_ workers: Set<SessionID>, now: Date, dependencies deps: Dependencies) {
        var history = deps.history()
        let before = history.workers
        history.workers = workers
        deps.setHistory(history)
        guard let before else { return }
        for id in workers.subtracting(before) {
            deps.sendEvent(LeitstandEvent(
                at: now, kind: .delegationStarted, project: deps.workerProject(id),
                sessionID: CockpitRootView.leitstandID(id),
            ))
        }
    }
}
