import CoreDomain
import Foundation

extension CockpitRootView {
    /// `goals`: the caller's `completionGoals()` when it needs them as well (root facts read both).
    func completedWorkspaceTasks(goals: [SessionID: SessionGoalSnapshot]? = nil) -> [SessionID: OrchestrationTask] {
        let leads = Set((orchestration?.state.settings.projectLeads ?? []).map(\.sessionID)
            + (orchestration?.state.settings.projectLeadAssignments ?? []).compactMap { $0.provisioning?.sessionID })
        return CockpitProjectCompletion.completedTasks(
            sessions: workspaceSessions, visible: Set(workspaceTiles.visibleSessions(in: workspaceSessions).map(\.id)),
            leads: leads, tasks: orchestration?.state.tasks ?? [], links: CockpitWorkerLinks.shared.links,
            goals: goals ?? completionGoals(),
            running: Set(workspaceSessions.filter { runtimeStore.runtime(for: $0.id)?.lifecycle.isRunning == true }
                .map(\.id)),
        )
    }

    func completionGoals(now: Date = Date()) -> [SessionID: SessionGoalSnapshot] {
        let pairs = CockpitNativeGoalObservation.latestGoals.map { ($0.reference.sessionID, $0) }
        let observations = Dictionary(pairs, uniquingKeysWith: { $0.readStartedAt > $1.readStartedAt ? $0 : $1 })
        return Dictionary(uniqueKeysWithValues: workspaceSessions.compactMap { session in
            if session.isClaudeSession {
                return cachedSessionGoal(session).map { (session.id, $0) }
            }
            guard let observation = observations[session.id], now.timeIntervalSince(observation.observedAt) <= 90,
                  observation.reference.accountID == session.accountID,
                  observation.reference.historyAccountID == session.effectiveHistoryAccountID,
                  observation.reference.threadID == session.threadID,
                  observation.reference.workingDirectory == session.path else { return nil }
            return (session.id, Self.goalSnapshot(observation.goal))
        })
    }

    func finishedProjectIDs(
        statuses: [SessionID: SessionStatus], completed: [SessionID: OrchestrationTask]? = nil,
        goals: [SessionID: SessionGoalSnapshot]? = nil,
    ) -> Set<ProjectID> {
        let links = CockpitWorkerLinks.shared
        let goals = goals ?? completionGoals()
        let completed = completed ?? completedWorkspaceTasks(goals: goals)
        let leads = Set((orchestration?.state.settings.projectLeads ?? []).map(\.sessionID)
            + (orchestration?.state.settings.projectLeadAssignments ?? []).compactMap { $0.provisioning?.sessionID })
        var blocked = Set(workspaceSessions.filter(projectCompletionAwaitsInput).map(\.projectID))
        blocked.formUnion((orchestration?.state.settings.projectLeads ?? []).compactMap {
            CockpitChatDraftStore.hasDraft(prefix: "project-lead|\($0.projectID)|\($0.id)|") ? $0.projectID : nil
        })
        let byID = Dictionary(workspaceSessions.map { ($0.id, $0) }) { first, _ in first }
        blocked.formUnion(links.approvals.compactMap { byID[$0.requester]?.projectID })
        blocked.formUnion(links.links.compactMap { id, link in
            !link.reported || link.accepted != true ? byID[id]?.projectID : nil
        })
        blocked.formUnion((orchestration?.state.tasks ?? []).compactMap { task in
            guard !task.isArchived, let identity = task.responsibleSession,
                  let session = byID[identity.sessionID],
                  OrchestrationCurrentSession.matches(identity, session),
                  completed[session.id] == nil,
                  !CockpitProjectCompletion.isIdleLeadAssignment(
                      task, session: session, isLead: leads.contains(session.id),
                      status: statuses[session.id], goal: goals[session.id],
                  ),
                  task.snapshot.status != .completed || task.snapshot.blocker != nil else { return nil }
            return session.projectID
        })
        blocked.formUnion(NativeInstructionJournal.shared.records.values.compactMap {
            [.waiting, .sending, .submitted, .unknown].contains($0.receipt.phase) || $0.receipt.needsGoalObservation
                ? $0.receipt.target.projectID : nil
        })
        blocked.formUnion((orchestration?.state.projectLeadCampaigns ?? []).flatMap(\.deliveries).compactMap {
            $0.status == .completed ? nil : $0.projectID
        })
        blocked.formUnion(completionProjectsWithPendingDelegations(.init(), completed: completed))
        return withoutScreenDrafts(CockpitProjectCompletion.finishedProjects(
            sessions: workspaceSessions, visible: Set(workspaceTiles.visibleSessions(in: workspaceSessions).map(\.id)),
            leads: leads, completed: Set(completed.keys),
            statuses: statuses, blocked: blocked,
        ))
    }

    /// A blocked project only drops out, so the terminal screens are read last and only for the
    /// projects still finished: reading every tile's screen was a third of the root facts (sample of
    /// build 1615, ~4 % of the main thread at rest).
    private func withoutScreenDrafts(_ finished: Set<ProjectID>) -> Set<ProjectID> {
        finished.subtracting(workspaceSessions.filter {
            finished.contains($0.projectID) && screenHoldsDraft($0)
        }.map(\.projectID))
    }

    private func projectCompletionAwaitsInput(_ session: WorkspaceSession) -> Bool {
        waitsForUser(session.id) || scopeStopped(session) || userPausedGoal(session)
            || CockpitWorkerLinks.shared.queuedInputs[session.id]?.isEmpty == false
            || CockpitChatDraftStore.hasDraft(session: session.id, account: session.accountID)
            || unsentMessageHold(session.id) != nil
    }

    private func screenHoldsDraft(_ session: WorkspaceSession) -> Bool {
        let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle
        return ClaudeUnsentMessages.isUserDraft(
            session.id, inputScreen: lifecycle?.liveInputScreenText ?? "",
            process: lifecycle?.processIdentifier, generation: lifecycle?.userInputGeneration,
        )
    }

    /// Both existing close paths observe the same candidates in the same maintenance cycle.
    /// A restart conservatively begins another quiet interval; no deadline store or timer is added.
    func quietCompletedSessionIDs(holdingTypingLock: SessionID? = nil, now: Date = Date()) -> Set<SessionID> {
        let tasks = completedWorkspaceTasks(), links = CockpitWorkerLinks.shared.links
        let statuses = sessionPresentationFacts().statuses
        let candidates = workspaceSessions.filter {
            tasks[$0.id] != nil && mayCloseFinishedWorker(
                $0, link: links[$0.id], holdingTypingLock: $0.id == holdingTypingLock, status: statuses[$0.id],
            )
        }
        let identities = Dictionary(uniqueKeysWithValues: candidates.compactMap { session in
            tasks[session.id].map { (
                session.id,
                CockpitProjectCompletion.identity($0, session: session, link: links[session.id]),
            ) }
        })
        let lastActivity = Dictionary(uniqueKeysWithValues: candidates.compactMap { session in
            [
                runtimeStore.runtime(for: session.id)?.lifecycle.lastUserKeystroke,
                CockpitWorkerLinks.shared.lastInputAt[session.id],
                tasks[session.id]?.snapshot.lastUserTurnAt,
            ]
            .compactMap(\.self).max().map { (session.id, $0) }
        })
        return CockpitFinishedWorkerClosure.quiet.due(
            Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, SessionStatus.done) }),
            confirmedIdle: Set(candidates.map(\.id)), lastActivity: lastActivity, selected: nil,
            identities: identities, now: now,
        )
    }
}
