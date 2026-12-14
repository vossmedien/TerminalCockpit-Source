import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

extension CockpitRootView {
    /// A persisted digest is useful only while every current completion/input binding still matches.
    func projectCompletionIdentities(
        completed: [SessionID: OrchestrationTask], finished: Set<ProjectID>, now: Date = Date(),
    ) -> [ProjectID: String] {
        guard !CockpitGlobalStopPolicy.shared.isStopped else { return [:] }
        let goals = completionGoals(now: now)
        let sessions = Dictionary(grouping: workspaceSessions, by: \.projectID)
        let receipts = Dictionary(grouping: NativeInstructionJournal.shared.records.values.map(\.receipt)) {
            $0.target.projectID
        }
        return Dictionary(uniqueKeysWithValues: finished.compactMap { project in
            guard let binding = orchestration?.projectLead(for: project), let lead = projectLeadSession(binding),
                  let goal = goals[lead.id], [.absent, .complete].contains(goal.state),
                  let input = completedProjectLeadInput(lead, now: now),
                  pendingProjectLeadChat?.project.id != project,
                  focusedSessionID.flatMap({ id in workspaceSessions.first { $0.id.rawValue == id } })?.projectID
                  != project else { return nil }
            let members = (sessions[project] ?? []).sorted { $0.id.rawValue.uuidString < $1.id.rawValue.uuidString }
            var parts = input + [goal.objective ?? "", goal.native?.createdAt.map { String($0) } ?? ""]
            parts += members.flatMap { completedProjectSessionIdentity($0, task: completed[$0.id]) }
            parts += (receipts[project] ?? []).sorted { $0.intentID < $1.intentID }.map {
                "\($0.receiptID)|\($0.phase.rawValue)|\($0.nativeTurnID ?? "")|\($0.payloadDigest)"
            }
            let opened = recentWorkspace.entry(for: .project(project))
            guard let identity = CockpitProjectCompletion.presentationIdentity(
                lead: binding, parts: parts,
                manualOpenAt: opened?.isInitialFallback == false ? opened?.lastOpenedAt : nil,
            ) else { return nil }
            return (project, identity)
        })
    }

    private func completedProjectSessionIdentity(_ session: WorkspaceSession, task: OrchestrationTask?) -> [String] {
        var parts = task.map {
            CockpitProjectCompletion.identity($0, session: session, link: CockpitWorkerLinks.shared.links[session.id])
                + [$0.snapshot.lastUserTurnAt?.timeIntervalSince1970.description ?? ""]
        } ?? []
        let runtime = runtimeStore.runtime(for: session.id)?.lifecycle
        parts += [
            session.id.rawValue.uuidString,
            runtime?.userInputGeneration.map { String($0) } ?? "",
            runtime?.lastUserKeystroke?.timeIntervalSince1970.description ?? "",
            CockpitWorkerLinks.shared.lastInputAt[session.id]?.timeIntervalSince1970.description ?? "",
        ]
        return parts
    }

    private func completedProjectLeadInput(_ lead: WorkspaceSession, now: Date) -> [String]? {
        let runtime = runtimeStore.runtime(for: lead.id)
        guard let generation = runtime?.lifecycle.userInputGeneration,
              CockpitNativeQuestions.hasThreadActivityEvidence(for: lead, runtime: runtime, now: now),
              let entry = CockpitNativeQuestions.entries[lead.id],
              entry.snapshot.pending == nil, entry.snapshot.pendingAsyncQuestions.isEmpty,
              entry.snapshot.nativeThreadStatus != .active,
              entry.snapshot.nativeThreadStatus != .waitingOnApproval,
              entry.snapshot.nativeThreadStatus != .waitingOnUserInput,
              entry.snapshot.activeTurnID == nil, let ended = entry.snapshot.endedTurnID else { return nil }
        let live = CockpitNativeQuestions.liveEntry(for: lead, runtime: runtime, now: now)?.snapshot
        if let live {
            let resolved = Set(live.resolvedLiveAsyncOccurrenceIDs + live.closedLiveAsyncOccurrenceIDs)
            guard live.activeTurnID == nil, live.pending == nil, live.pendingAsyncQuestions.isEmpty,
                  live.nativeThreadStatus != .active, live.nativeThreadStatus != .waitingOnApproval,
                  live.nativeThreadStatus != .waitingOnUserInput,
                  live.liveAsyncQuestions.allSatisfy({ resolved.contains($0.occurrenceID) }) else { return nil }
        }
        return [
            lead.id.rawValue.uuidString,
            lead.projectID.rawValue.uuidString,
            lead.accountID.rawValue.uuidString,
            lead.effectiveHistoryAccountID.rawValue.uuidString,
            lead.threadID ?? "",
            lead.path,
            String(generation),
            ended,
            live?.endedTurnID ?? "",
        ]
            + entry.snapshot.recentUserInputs.map { "\($0.date.timeIntervalSince1970)|\($0.text)" }
    }

    func closeCompletedProjectPresentations() async {
        guard didBootstrapWorkspace, isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating else { return }
        guard !finishedProjectIDs(statuses: sessionPresentationFacts().statuses).isEmpty else {
            CockpitSidebarOrganizer.shared.observeCompletions([:])
            return
        }
        let inbox = DelegationInbox.standard
        let pending = try? await inbox.completionObservation()
        guard didBootstrapWorkspace, isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating else { return }
        let completed = completedWorkspaceTasks()
        let finished = finishedProjectIDs(statuses: sessionPresentationFacts().statuses, completed: completed)
        let blocked = pending.map { completionProjectsWithPendingDelegations($0, completed: completed) } ?? finished
        let identities = projectCompletionIdentities(completed: completed, finished: finished.subtracting(blocked))
        let organizer = CockpitSidebarOrganizer.shared
        organizer.observeCompletions(identities)
        if case let .project(id) = destination, organizer.closedProjects(matching: identities).contains(id),
           focusedSessionID == nil {
            destination = .allProjects
            selectedSessionID = nil
        }
    }

    func completionProjectsWithPendingDelegations(
        _ pending: DelegationCompletionObservation, completed: [SessionID: OrchestrationTask],
    ) -> Set<ProjectID> {
        let byID = Dictionary(workspaceSessions.map { ($0.id.rawValue, $0.projectID) }) { first, _ in first }
        let settled = Set(completed.keys.compactMap { CockpitWorkerLinks.shared.links[$0]?.delegationID })
        var blocked = Set<ProjectID>()
        let requests = pending.requests + Array(CockpitDelegationDeferrals.waiting.values)
            + Array(CockpitDelegationDeferrals.claimed.values)
        for request in requests {
            if let id = request.sessionID.flatMap(UUID.init(uuidString:)), let project = byID[id] {
                blocked.insert(project)
            }
            blocked.formUnion(completionProjects(at: request.workingDirectory))
            if let target = request.targetProject {
                blocked.formUnion(completionProjects(at: target))
            }
        }
        for receipt in pending.receipts where !settled.contains(receipt.id) {
            if let id = receipt.projectID.flatMap(UUID.init(uuidString:)) {
                blocked.insert(ProjectID(rawValue: id))
            }
            blocked.formUnion(completionProjects(at: receipt.workingDirectory))
        }
        return blocked
    }

    private func completionProjects(at path: String) -> Set<ProjectID> {
        var result = Set(projectController.projects.filter {
            $0.name == path || $0.canonicalPath == path || path.hasPrefix($0.canonicalPath + "/")
        }.map(\.id))
        if let project = CockpitWorktrees.projectID(containing: path) {
            result.insert(project)
        }
        return result
    }
}
