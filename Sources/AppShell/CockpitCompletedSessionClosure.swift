import CoreDomain
import Foundation
import OrchestrationFeature

enum CockpitCompletedSessionClosure {
    @MainActor static func permits(_ task: OrchestrationTask, session: WorkspaceSession, link: WorkerLink?) -> Bool {
        guard CockpitLeadHandbackObservation.permitsClosure(session.id),
              task.source.kind == .nativeGoal, task.source.nativeGoalCreatedAt != nil,
              CockpitSessionPresentationFacts.isCurrentCompletion(
                  task, session: session, nativeGoalCreatedAt: task.source.nativeGoalCreatedAt,
              ) else { return false }
        // A worker's own "complete" is not its lead's acceptance of the returned work.
        return link.map {
            CockpitFinishedWorkerClosure.isDue($0, goal: .complete, now: Date())
                && $0.handoff?.goal == task.source.goal
        } ?? true
    }

    @MainActor static func presentationMarker(
        for task: OrchestrationTask, session: WorkspaceSession,
    ) -> String? {
        guard let thread = session.threadID, let createdAt = task.source.nativeGoalCreatedAt else { return nil }
        return "native|\(session.id.rawValue)|\(thread)|\(createdAt)"
    }

    @MainActor static func presentationWasDelivered(
        for task: OrchestrationTask, session: WorkspaceSession, delay: TimeInterval = 0,
    ) -> Bool {
        guard let marker = presentationMarker(for: task, session: session) else { return false }
        return CockpitFinishedWork.presentation.permitsClosure(sessionID: session.id, marker: marker, delay: delay)
    }
}

extension CockpitRootView {
    /// The coordinator's completion workflow, separate from the inactivity timer. A worker report
    /// alone is insufficient: its own native Goal and accepted task must both be complete.
    func closeCompletedSessionTiles() async {
        guard didBootstrapWorkspace, isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating,
              let orchestration, !orchestration.isPaused,
              orchestration.state.settings.mode == .steer else { return }
        let completed = Set(orchestration.state.tasks.compactMap { task -> SessionID? in
            guard !task.isArchived, task.snapshot.status == .completed,
                  let identity = task.responsibleSession,
                  // Workers close through their own accepted contract, independently of this
                  // task's cached status and the user's foreground completion presentation.
                  CockpitWorkerLinks.shared.links[identity.sessionID] == nil,
                  orchestration.nativeGoalStatuses[identity.sessionID] == "complete",
                  let session = workspaceSessions.first(where: { $0.id == identity.sessionID }),
                  CockpitCompletedSessionClosure.presentationWasDelivered(
                      for: task, session: session, delay: orchestration.state.settings.workerCloseDelay,
                  )
            else { return nil }
            return identity.sessionID
        })
        for session in workspaceSessions where completed.contains(session.id)
            && mayCloseFinishedWorker(session, link: nil)
            && canDeactivateSession(session, requiresRunningProcess: false) {
            await closeCompletedSessionTile(session, orchestration: orchestration)
        }
    }

    private func closeCompletedSessionTile(
        _ session: WorkspaceSession, orchestration: OrchestrationController,
    ) async {
        guard CockpitWorkerLinks.shared.links[session.id] == nil,
              !isReopenedWorkerProtected(session, link: nil) else { return }
        do {
            try await CockpitTypingLock.tryRun(session.id) {
                let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
                guard let task = completedWorkspaceTasks()[session.id],
                      CockpitCompletedSessionClosure.presentationWasDelivered(
                          for: task, session: session, delay: orchestration.state.settings.workerCloseDelay,
                      ),
                      let createdAt = task.source.nativeGoalCreatedAt,
                      try await verifiedSessionIdle(
                          session, requireComplete: true, expectedGoalCreatedAt: createdAt,
                          expectedGoalObjective: task.source.goal,
                      ), canDeactivateSession(session, holdingTypingLock: true, requiresRunningProcess: false),
                      !orchestration.isPaused, orchestration.state.settings.mode == .steer,
                      CockpitWorkerLinks.shared.links[session.id] == nil,
                      completionIsCurrent(task, session: session),
                      mayCloseFinishedWorker(session, link: nil, holdingTypingLock: true) else { return }
                try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
                try await closeSessionTile(session, automatic: true)
                await orchestration.noteSessionEvent(
                    "Erledigtes natives Ziel bestätigt; Orchestrator hat die Session geschlossen. "
                        + "Neue Aufgaben starten in einer neuen Session mit eigenem Goal.",
                    sessionID: session.id, sessionTitle: session.session, failed: false, reached: true,
                )
            }
        } catch {
            CockpitOrchestrationLog.logger.notice(
                "completion close unconfirmed; tile retained: \(session.id.rawValue, privacy: .public)",
            )
        }
    }

    private func completionIsCurrent(_ task: OrchestrationTask, session: WorkspaceSession) -> Bool {
        orchestration?.state.tasks.contains(where: {
            $0.id == task.id && $0.source.nativeGoalCreatedAt == task.source.nativeGoalCreatedAt
                && $0.source.goal == task.source.goal
                && CockpitCompletedSessionClosure.permits(
                    $0, session: session, link: CockpitWorkerLinks.shared.links[session.id],
                )
        }) == true
    }
}
