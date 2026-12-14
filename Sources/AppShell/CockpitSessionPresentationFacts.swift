import CoreDomain
import Foundation
import OrchestrationFeature

/// One coherent value per root render; reading a row never walks the orchestration inventory again.
struct CockpitSessionPresentationFacts: Equatable {
    let statuses: [SessionID: SessionStatus]
    let background: [SessionID: SessionBackgroundWork]
    let subagents: [SessionID: SessionSubagentSummary]
    let signals: [SessionID: SessionStatus.Signals]

    /// Native catalogs name the owning thread as parent; the activity list uses parentID only
    /// for nested workflow children. Keep the original binding outside this display copy.
    static func displayWork(_ work: SessionBackgroundWork, rootThreadID: String?) -> SessionBackgroundWork {
        guard let rootThreadID else { return work }
        var display = work
        display.items = work.items.map { item in
            var item = item
            if item.parentID == rootThreadID {
                item.parentID = nil
            }
            return item
        }
        return display
    }

    @MainActor static func isCurrentCompletion(
        _ task: OrchestrationTask, session: WorkspaceSession, nativeGoalCreatedAt: Int64?,
    ) -> Bool {
        guard !task.isArchived, task.snapshot.status == .completed,
              let identity = task.responsibleSession, OrchestrationCurrentSession.matches(identity, session)
        else { return false }
        // Claude's legacy goal has no native createdAt; explicit tasks keep their existing binding.
        guard task.source.kind == .nativeGoal, session.providerDescriptor.supportsCodexGoalProtocol else { return true }
        guard let createdAt = task.source.nativeGoalCreatedAt else { return false }
        return createdAt == nativeGoalCreatedAt
    }

    /// Propagate proven child work through explicit links once; a saved report cannot end a new turn.
    static func includingWorkers(
        _ signals: [SessionID: SessionStatus.Signals], sessions: [WorkspaceSession], links: [SessionID: WorkerLink],
    ) -> [SessionID: SessionStatus.Signals] {
        var indexed: [SessionID: WorkspaceSession] = [:]
        indexed.reserveCapacity(sessions.count)
        for session in sessions where indexed[session.id] == nil {
            indexed[session.id] = session
        }
        return includingWorkers(signals, sessionsByID: indexed, links: links)
    }

    static func includingWorkers(
        _ signals: [SessionID: SessionStatus.Signals], sessionsByID sessions: [SessionID: WorkspaceSession],
        links: [SessionID: WorkerLink],
    ) -> [SessionID: SessionStatus.Signals] {
        var result = signals
        // Questions and failures keep their presentation priority without hiding proven work.
        var queue = signals.compactMap { id, value in
            value.activity.isBusy || value.activeSubagents > 0 || value.backgroundTasks > 0
                || value.activeWorkers > 0 ? id : nil
        }
        var queued = Set(queue)
        var position = 0
        while position < queue.count {
            let worker = queue[position]
            position += 1
            guard let link = links[worker], link.parent != worker,
                  let session = sessions[worker], sessions[link.parent] != nil,
                  link.projectID == nil || link.projectID == session.projectID,
                  var parent = result[link.parent] else { continue }
            parent.activeWorkers += 1
            result[link.parent] = parent
            if queued.insert(link.parent).inserted {
                queue.append(link.parent)
            }
        }
        return result
    }
}

extension CockpitRootView {
    /// One computation of the facts at `now`; `sessionPresentationFacts(now:)` serves it from
    /// `CockpitSessionFactsStore`. Every time window decides through `CockpitFactsClock.within`.
    func computeSessionPresentationFacts(now: Date = Date()) -> CockpitSessionPresentationFacts {
        measuredSessionPresentationFacts(now: now).value
    }

    func measuredSessionPresentationFacts(
        now: Date,
    ) -> (value: CockpitSessionPresentationFacts, reading: CockpitFactsClock.Reading) {
        CockpitFactsClock.measure(at: now) { sessionPresentationFactsBody(now: now) }
    }

    private func sessionPresentationFactsBody(now: Date) -> CockpitSessionPresentationFacts {
        _ = sessionGoalUIRevision
        var sessions: [SessionID: WorkspaceSession] = [:]
        sessions.reserveCapacity(workspaceSessions.count)
        for session in workspaceSessions where sessions[session.id] == nil {
            sessions[session.id] = session
        }
        // The newest snapshot of a session lies inside the window exactly when any of them does.
        let snapshots = (orchestration?.nativeDisplaySnapshots(observedAfter: .distantPast) ?? [:])
            .filter { id, snapshot in
                CockpitFactsClock.within(90, of: snapshot.capturedAt, now: now)
                    && sessions[id].map { OrchestrationCurrentSession.matches(snapshot.identity, $0) } == true
            }
        let background = boundBackgroundWork(snapshots, existing: sessionBackgroundWork, now: now)
        var completed = Set<SessionID>()
        for task in orchestration?.state.tasks ?? [] {
            guard let id = task.responsibleSession?.sessionID, let session = sessions[id],
                  CockpitSessionPresentationFacts.isCurrentCompletion(
                      task, session: session, nativeGoalCreatedAt: snapshots[id]?.nativeGoalCreatedAt,
                  ) else { continue }
            completed.insert(id)
        }
        let decisions = claudeDecisionSessionIDs()
        let raw = rawSessionSignals(
            sessions: workspaceSessions, snapshots: snapshots, completed: completed,
            background: background, decisions: decisions, now: now,
        )
        let signals = CockpitSessionPresentationFacts.includingWorkers(
            raw, sessionsByID: sessions, links: CockpitWorkerLinks.shared.links,
        )
        return .init(
            statuses: signals.mapValues(SessionStatus.resolve), background: background,
            subagents: sessionSubagentIndex, signals: signals,
        )
    }

    private func rawSessionSignals(
        sessions: [WorkspaceSession], snapshots: [SessionID: OrchestrationRuntimeSnapshot],
        completed: Set<SessionID>, background: [SessionID: SessionBackgroundWork],
        decisions: Set<SessionID>, now: Date,
    ) -> [SessionID: SessionStatus.Signals] {
        var raw: [SessionID: SessionStatus.Signals] = [:]
        raw.reserveCapacity(sessions.count)
        for session in sessions where raw[session.id] == nil {
            let runtime = runtimeStore.runtime(for: session.id)
            let snapshot = snapshots[session.id]
            let activity = CockpitNativeQuestions.presentationActivity(
                for: session, runtime: runtime, coordinator: snapshot, now: now,
            )
            raw[session.id] = sessionSignals(
                for: session, goalStatus: freshGoalStatus(for: session, snapshot: snapshot),
                threadStatus: activity.status, hasNativeStatusEvidence: activity.hasEvidence,
                hasActiveTurn: activity.hasActiveTurn, completedTask: completed.contains(session.id),
                work: background[session.id], decisions: decisions,
            )
        }
        return raw
    }

    private func boundBackgroundWork(
        _ snapshots: [SessionID: OrchestrationRuntimeSnapshot], existing: [SessionID: SessionBackgroundWork],
        now: Date,
    ) -> [SessionID: SessionBackgroundWork] {
        var result = existing
        for (id, snapshot) in snapshots {
            guard let work = snapshot.backgroundWork, WorkerActivity.isCurrent(work, now: now) else { continue }
            let display = CockpitSessionPresentationFacts.displayWork(work, rootThreadID: snapshot.identity.threadID)
            let previous = result[id].flatMap { WorkerActivity.isCurrent($0, now: now) ? $0 : nil }
            result[id] = previous.map(display.merging) ?? display
        }
        return result
    }
}
