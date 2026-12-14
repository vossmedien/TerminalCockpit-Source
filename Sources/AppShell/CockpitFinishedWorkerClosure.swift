import CockpitInboxFeature
import CodexAPI
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature

/// Report intake, business acceptance and native completion are separate closure requirements.
/// Closing preserves history, Goal and worktree through the existing tile lifecycle.
enum CockpitFinishedWorkerClosure {
    @MainActor static let quiet = CockpitInactiveSessionDeactivator(quietPeriod: { 30 * 60 })
    static func isDue(
        _ link: WorkerLink, goal: SessionGoalSnapshot.State?, now: Date, workAccepted: Bool = false,
        delay: TimeInterval = 0,
    ) -> Bool {
        guard link.reported, link.accepted == true || workAccepted, link.outcome == .success,
              delay.isFinite, delay >= 0, let reportedAt = link.reportedAt,
              reportedAt >= link.startedAt, now.timeIntervalSince(reportedAt) >= delay else { return false }
        return CockpitWorkerRetirement.goalPermitsClosure(goal, accepted: link.accepted == true)
    }

    static func hasOpenChildren(
        _ session: SessionID, links: [SessionID: WorkerLink], acceptedWorkers: Set<SessionID> = [],
    ) -> Bool {
        links.contains { id, link in
            link.parent == session
                &&
                (!link.reported || (link.accepted != true && !acceptedWorkers.contains(id)) || link
                    .outcome != .success)
        }
    }

    static func reportWasReceived(_ receipt: NativeInstructionReceipt) -> Bool {
        receipt.authorizationScope == "worker-report"
            && [.accepted, .resultSubmitted, .verified].contains(receipt.phase)
            && receipt.nativeTurnID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    /// Without the focus lock, a keystroke, delivered input or own user turn after the report keeps the tile.
    static func inputPrecedesReport(_ link: WorkerLink?, lastInput: Date?) -> Bool {
        guard let reportedAt = link?.reportedAt else { return false }
        return lastInput.map { $0 < reportedAt } ?? true
    }

    static func gitAcceptanceIsCurrent(_ link: WorkerLink, evidence: BranchEvidence?) -> Bool {
        guard link.accepted == true, let evidence, let branch = link.branch else { return false }
        return evidence.branch == branch && evidence.isEmpty
    }

    @MainActor static func matchesGoal(
        _ goal: CodexThreadGoalSnapshot, session: WorkspaceSession, link: WorkerLink,
        launch: NativeInstructionReceipt, createdAt: Int64,
    ) -> Bool {
        guard goal.state == .complete, goal.createdAt == createdAt, goal.objective == link.handoff?.goal,
              launch.intentID == link.handoff?.intentID, launch.intentID == "worker-handoff:" + link.delegationID,
              launch.target.projectID == session.projectID,
              CockpitRootView.continuesLaunch(session, launch: launch), launch.launchState == .bound,
              launch.nativeTurnID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
              let plan = launch.launchPlan, plan.handoffID == launch.intentID,
              plan.parentSessionID == link.parent, plan.workingDirectory == link.launchDirectory(of: session.path),
              createdAt >= Int64((launch.launchBeganAt ?? launch.queuedAt).timeIntervalSince1970),
              [.accepted, .resultSubmitted, .verified].contains(launch.phase) else { return false }
        return CockpitRootView.nativeInstructionPayloadDigest(payloadIdentity: "worker-goal/v1", text: goal.objective)
            == plan.requestedGoalDigest
    }
}

extension CockpitRootView {
    func closeFinishedWorkerTiles(now: Date = Date()) async {
        guard didBootstrapWorkspace, isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating else { return }
        await closeWorkerTilesWithoutWorktree()
        await closeFinishedExternalWorkers(now: now)
        await retireClosedWorkerWorktrees(now: now)
        for session in workspaceSessions {
            // A worker without worktree has its own rule; this contract could only fail on the missing folder.
            // Every reported worker passed by names the rule that decides instead (TC#183).
            guard let link = CockpitWorkerLinks.shared.links[session.id],
                  CockpitWorkerRetention.judges(finishedWorkerSkip(session, link: link), link.delegationID)
            else { continue }
            let goal = await retiringWorkerGoal(session)
            // A focused tile never closes; while its contract is stale, focusing it starts no delay.
            guard await recordWorkerFocus(session, link: link, goal: goal, now: now) else {
                CockpitWorkerRetention.note(link.delegationID, "Lead-Abnahme noch nicht belegt")
                continue
            }
            if let reason = CockpitWorkerRetirement.retentionReason(workerTileFacts(session, link: link, goal: goal)) {
                CockpitWorkerRetention.note(link.delegationID, reason)
                continue
            }
            do {
                try await closeFinishedWorker(session, link: link, goal: goal, now: now)
            } catch {
                CockpitWorkerRetention.note(link.delegationID, "Schließen unbestätigt: \(error.localizedDescription)")
            }
        }
        await closeCompletedProjectPresentations()
    }

    func workerTileFacts(
        _ session: WorkspaceSession, link: WorkerLink, goal: SessionGoalSnapshot?,
    ) -> CockpitWorkerRetirement.TileFacts {
        workerTileFacts(session, accepted: link.accepted == true, goal: goal)
    }

    func workerTileFacts(
        _ session: WorkspaceSession, accepted: Bool, goal: SessionGoalSnapshot?,
    ) -> CockpitWorkerRetirement.TileFacts {
        .init(
            isLead: orchestration?.projectLeadClosureRole(projectID: session.projectID, sessionID: session.id)
                != .nonLead,
            isFocusedOrSelected: tileHoldsUserFocus(session.id),
            hasUnsavedInput: workerInputHold(session.id) != nil
                || CockpitChatDraftStore.hasDraft(session: session.id, account: session.accountID),
            ownsOpenWorkers: CockpitFinishedWorkerClosure.hasOpenChildren(
                session.id, links: CockpitWorkerLinks.shared.links,
            ),
            accepted: accepted, goal: goal?.state,
        )
    }

    /// Closes the tile, then retires the worktree and branch only while untouched and integrated.
    private func closeFinishedWorker(
        _ session: WorkspaceSession, link: WorkerLink, goal: SessionGoalSnapshot?, now: Date,
    ) async throws {
        // The time-based conditions first: the acceptance contract runs several git commands per
        // worker, and a worker waiting out its close delay repeated them on every pass. The close
        // delay is checked again after the contract: a first focus meanwhile restarts it.
        guard let branch = link.branch else { return CockpitWorkerRetention.note(link.delegationID, "ohne Branch") }
        if let hold = closeDelayHold(session, link: link, goal: goal, now: now) {
            return CockpitWorkerRetention.note(link.delegationID, hold)
        }
        guard let contract = try await checkedWorkerContract(session, link: link, goal: goal, now: now) else { return }
        if let hold = closeDelayHold(session, link: link, goal: goal, now: now) {
            return CockpitWorkerRetention.note(link.delegationID, hold)
        }
        var closed = false
        try await CockpitTypingLock.tryRun(session.id) {
            let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
            if !session.isClaudeSession {
                guard try await verifiedSessionIdle(
                    session, requireComplete: true, expectedGoalCreatedAt: contract.createdAt,
                    expectedGoalObjective: contract.objective, workerCompletion: { goal in
                        contract.liveIsCurrent() && contract.matchesGoal(goal)
                    },
                ) else { return }
            }
            let mayCloseNow = { finishedWorkerMayCloseNow(session, link: link, goal: goal, contract, permit) }
            // The lead's acceptance suffices; its push follows on the lead's side. The worktree stays.
            guard await GitParallelWork.worktreeIsCleanAndPushed(
                URL(fileURLWithPath: session.path), onBranch: branch, atRevision: contract.acceptedRevision,
                requiresPublication: link.accepted != true, executor: CockpitGitWorkspace.executor,
            ) || CockpitWorkerRetention.unpublished(link), await contract.isCurrent(), mayCloseNow() else { return }
            try await closeSessionTile(
                session, automatic: true, reason: "Abgenommen; Schließfrist abgelaufen", stillAllowed: mayCloseNow,
            )
            closed = true
            CockpitOrchestrationLog.logger.notice("closed finished worker \(link.delegationID, privacy: .public)")
        }
        guard closed else {
            let hold = finishedWorkerHold(session, link: link, allowsFocusedCompletion: true)
            return CockpitWorkerRetention.note(link.delegationID, hold ?? "Eingabe läuft oder Stopp aktiv")
        }
        // Cleanup is the Cockpit's: the worker must not remove the folder it runs in.
        await retireWorkerWorktree(session, link: link)
    }

    /// Git only on new facts: a failed contract repeated its commands on every pass for an unaccepted worker.
    private func checkedWorkerContract(
        _ session: WorkspaceSession, link: WorkerLink, goal: SessionGoalSnapshot?, now: Date,
    ) async throws -> WorkerClosureContract? {
        let facts = "\(link.accepted == true)|\(CockpitFinishedWorkerClosure.acceptedPresentation(session) != nil)"
        guard CockpitWorkerRetention.contractCheckDue(link.delegationID, facts: facts, now: now) else { return nil }
        if let contract = try await finishedWorkerContract(session, link: link, goal: goal),
           await contract.isCurrent() {
            return contract
        }
        CockpitWorkerRetention.contractChecks[link.delegationID] = (now, facts)
        CockpitWorkerRetention.note(link.delegationID, "Lead-Abnahme noch nicht belegt")
        return nil
    }

    /// Never the tile in view: the user may be reading or typing there. Checked again right before the
    /// close, after the completion record was saved (that save suspends).
    private func finishedWorkerMayCloseNow(
        _ session: WorkspaceSession, link: WorkerLink, goal: SessionGoalSnapshot?, _ contract: WorkerClosureContract,
        _ permit: CockpitGlobalStopPermit,
    ) -> Bool {
        (try? CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)) != nil
            && !tileHoldsUserFocus(session.id) && contract.liveIsCurrent()
            && closeDelayHold(session, link: link, goal: goal, now: Date()) == nil
            && mayCloseFinishedWorker(
                session, link: link, holdingTypingLock: true,
                acceptedChildren: contract.acceptedChildren, allowsFocusedCompletion: true,
            )
    }

    func finishedWorkerContract(
        _ session: WorkspaceSession, link: WorkerLink, goal: SessionGoalSnapshot?,
    ) async throws -> WorkerClosureContract? {
        guard let accepted = try await workerAcceptanceCheck(session, link: link),
              let intentID = link.handoff?.intentID,
              let launchRecord = try await NativeInstructionJournal.shared.lookup(intentID),
              let objective = link.handoff?.goal else { return nil }
        let launch = launchRecord.receipt
        let created = workerGoalCreation(session, link: link, launch: launch)
        guard session.isClaudeSession || created.count == 1 else { return nil }
        let createdAt = session.isClaudeSession ? nil : created.first
        var children: [SessionID: () -> Bool] = [:]
        var records = [launchRecord] + accepted.records
        let links = CockpitWorkerLinks.shared.links.filter { $0.key == session.id || $0.value.parent == session.id }
        for (id, child) in links where child.parent == session.id && child.accepted != true {
            guard child.reported, child.outcome == .success,
                  let target = workspaceSessions.first(where: { $0.id == id }),
                  let check = try await workerAcceptanceCheck(target, link: child) else { return nil }
            children[id] = check.isCurrent
            records += check.records
        }
        guard let report = try await finishedWorkerReport(session, link: link, launch: launch) else { return nil }
        records.append(report)
        return WorkerClosureContract(
            acceptedRevision: accepted.revision, createdAt: createdAt, objective: objective,
            acceptedChildren: Set(children.keys), records: records, liveIsCurrent: {
                accepted.isCurrent() && children.values.allSatisfy { $0() }
                    && CockpitWorkerLinks.shared.links
                    .filter { $0.key == session.id || $0.value.parent == session.id } == links
                    && finishedWorkerReportWasReceived(session, link: link, record: report, launch: launch)
                    && (!session.isClaudeSession || claudeWorkerGoalIsCurrent(
                        cachedSessionGoal(session) ?? goal, objective: objective, link: link,
                    ))
            }, matchesGoal: { goal in
                guard let createdAt else { return false }
                return CockpitFinishedWorkerClosure.matchesGoal(
                    goal, session: session, link: link, launch: launch, createdAt: createdAt,
                )
            },
        )
    }

    private func workerGoalCreation(
        _ session: WorkspaceSession, link: WorkerLink, launch: NativeInstructionReceipt,
    ) -> Set<Int64> {
        var created = Set((orchestration?.state.tasks ?? []).compactMap { task -> Int64? in
            guard !task.isArchived, task.source.kind == .nativeGoal, task.source.goal == link.handoff?.goal,
                  task.responsibleSession.map({ OrchestrationCurrentSession.matches($0, session) }) == true
            else { return nil }
            return task.source.nativeGoalCreatedAt
        })
        if let observation = launch.goalObservation,
           observation.objectiveDigest == launch.launchPlan?.requestedGoalDigest {
            created.insert(observation.createdAt)
        }
        for decision in orchestration?.state.journal ?? [] {
            guard let receipt = decision.independentWork?.receipt,
                  receipt.nativeInstruction.receiptID == launch.receiptID,
                  let timestamp = receipt.matchingGoalCreatedAt else { continue }
            created.insert(timestamp)
        }
        return created
    }

    /// The completed handoff goal, or none at all once the branch was accepted by integration.
    private func claudeWorkerGoalIsCurrent(_ goal: SessionGoalSnapshot?, objective: String, link: WorkerLink) -> Bool {
        guard let goal else { return false }
        if goal.state == .absent || goal.state == .unknown {
            return CockpitWorkerLinks.shared.links.values.contains { $0 == link && $0.accepted == true }
        }
        return goal.state == .complete && goal.objective.map { CockpitSessionInputs.exactGoal($0, objective) } == true
    }
}
