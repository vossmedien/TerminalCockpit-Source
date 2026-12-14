import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature
import SessionFeature

/// The notice shown when an ended delegation still had the user's own inputs waiting.
private let waitingInputsRetired: String.LocalizationValue =
    "Wartende Eingaben der Delegation entfallen; eigene Anweisungen des Nutzers bleiben mit ihrer Quittung."

/// A frontend ending is not proof that its native work failed. Reporting and delivery
/// keep their existing owners; this rule only admits synthetic end reports.
enum CockpitDelegationTerminalOutcome {
    enum Decision: Equatable {
        case wait
        case missingHandback
        case report(DelegationOutcome)
    }

    /// Both receipt families and reports still awaiting intake protect the original handback.
    static func hasOriginalReport(_ delegation: String, in inbox: DelegationInbox) -> Bool {
        inbox.externalReceipt(id: delegation)?.report != nil
            || inbox.pendingReportDelegationIDs().contains(delegation)
    }

    static func decide(
        reported: Bool, hasReport: Bool,
        goal: (state: String?, objective: String?, createdAt: Int64?),
        originalGoal: (objective: String?, createdAt: Int64?), originallyGoalless: Bool = false,
        processRunning: Bool?, stopped: Bool, overdue: Bool,
    ) -> Decision {
        let goalState = goal.state, goalObjective = goal.objective, goalCreatedAt = goal.createdAt
        let originalGoalCreatedAt = originalGoal.createdAt
        let originalGoal = originalGoal.objective
        guard !reported, !hasReport else { return .wait }
        if goalState == "absent" {
            guard originallyGoalless, originalGoal == nil, goalObjective == nil,
                  goalCreatedAt == nil, originalGoalCreatedAt == nil else { return .wait }
        } else {
            // Both the original objective and creation identity must match.
            guard let originalGoal, originalGoal.contains(where: { !$0.isWhitespace }),
                  goalObjective == originalGoal, let originalGoalCreatedAt,
                  goalCreatedAt == originalGoalCreatedAt else { return .wait }
        }
        // Completion alone proves neither product acceptance nor formal report delivery.
        guard goalState != "complete" else { return .missingHandback }
        // Missing/restoring frontends and unreadable Goals cannot prove cancellation.
        guard let processRunning, let goalState, ["active", "absent"].contains(goalState) else { return .wait }
        if processRunning, overdue {
            return .report(.timeout)
        }
        if !processRunning, stopped, goalState == "absent" {
            return .report(.cancelled)
        }
        return .wait
    }
}

extension CockpitRootView {
    /// Restored links must not turn an original report or native completion into failure.
    func noticeEndedWorkers(in inbox: DelegationInbox = .standard, links: CockpitWorkerLinks = .shared) async {
        guard didBootstrapWorkspace, isPrimaryWindow else { return }
        await noticeEndedWorkersPass(in: inbox, links: links)
    }

    /// The pass itself, without the window and bootstrap gate that only a running app can satisfy.
    func noticeEndedWorkersPass(in inbox: DelegationInbox = .standard, links: CockpitWorkerLinks = .shared) async {
        let pending = await Task.detached(priority: .utility) { inbox.pendingReports() }.value
        let reported = await restoreEndedWorkerReports(
            in: inbox, pending: Set(pending.map(\.report.delegationID)), links: links,
        )
        let reads = EndedWorkerPassReads(workspaceSessions)
        for (worker, link) in links.links where !link.reported {
            guard !reported.contains(link.delegationID) else { continue }
            await noticeEndedWorker(worker, link: link, in: inbox, links: links, reads: reads)
        }
    }

    private func restoreEndedWorkerReports(
        in inbox: DelegationInbox, pending: Set<String>, links: CockpitWorkerLinks,
    ) async -> Set<String> {
        var reportedDelegations = pending
        // Acknowledged files may have older restored links; unknown delivery stays with its owner.
        for record in NativeInstructionJournal.shared.records.values
            where record.receipt
            .authorizationScope ==
            "worker-report" {
            if let handoff = try? Self.workerReportHandoff(record.receipt.authorizationID) {
                _ = try? await NativeInstructionJournal.shared.lookup(handoff)
                let id = String(handoff.dropFirst("worker-handoff:".count))
                if !reportedDelegations.contains(id),
                   [.accepted, .resultSubmitted, .verified].contains(record.receipt.phase) {
                    let receipt = await Task.detached(priority: .utility) { inbox.externalReceipt(id: id) }.value
                    if let worker = links.worker(for: id),
                       var restored = links.links[worker], !restored.reported,
                       UUID(uuidString: receipt?.sessionID ?? "") == worker.rawValue,
                       let original = receipt?.report, let outcome = DelegationOutcome(rawValue: original.outcome),
                       let authority = try? verifiedWorkerReportAuthority(record, logging: false),
                       authority.target.sessionID == worker {
                        // Preserve historical fields; fill only metadata lost by the restored link.
                        restored.reportedAt = restored.reportedAt ?? original.reportedAt
                        restored.outcome = restored.outcome ?? outcome
                        links.link(worker, restored)
                        links.markReported(worker)
                    } else if Self.notesUnconfirmedReportOnce(id) {
                        CockpitOrchestrationLog.logger
                            .notice("Original report metadata unconfirmed; restored link retained")
                    }
                }
                reportedDelegations.insert(id)
            }
        }
        return reportedDelegations
    }

    private func noticeEndedWorker(
        _ worker: SessionID, link: WorkerLink, in inbox: DelegationInbox, links: CockpitWorkerLinks,
        reads: EndedWorkerPassReads,
    ) async {
        guard CockpitEndedWorkerBackoff.isDue(link.delegationID) else { return }
        let decision = await workerTerminalDecision(
            worker, delegation: link.delegationID, handoff: link.handoff, startedAt: link.startedAt,
            overdue: link.isOverdue, in: inbox, links: links, reads: reads,
        )
        CockpitEndedWorkerBackoff.note(decision, for: link.delegationID)
        guard links.links[worker] == link else { return }
        finishEndedWorker(decision, link: link, in: inbox, links: links)
    }

    /// Linked and orchestrator-owned workers use the same Goal identity and original-report guards.
    /// `reads`: the pass's shared tile index; a single decision indexes the live tiles itself.
    func workerTerminalDecision(
        _ worker: SessionID, delegation: String, handoff: WorkerHandoffBinding?, startedAt: Date,
        overdue: Bool, in inbox: DelegationInbox, links: CockpitWorkerLinks = .shared,
        reads given: EndedWorkerPassReads? = nil,
    ) async -> CockpitDelegationTerminalOutcome.Decision {
        // The archive keeps open workers hot; should one be archived anyway, absence must not end it.
        windowRegistry.unarchive([worker])
        let reads = given ?? EndedWorkerPassReads(workspaceSessions)
        reads.follow(workspaceSessions)
        let running = runtimeStore.runtime(for: worker)?.lifecycle.isRunning
        let session = reads.session(worker)
        var goal = session.flatMap { cachedSessionGoal($0) }
        let stopped = CockpitWorkerLiveness.hasStopped(worker, running: running != false, startedAt: startedAt)
        // Stopped Claude workers leave the activity cache before the liveness grace expires.
        if stopped, let session, session.isClaudeSession {
            goal = try? await readSessionGoal(session)
        }
        let hasReport = await Task.detached(priority: .utility) {
            CockpitDelegationTerminalOutcome.hasOriginalReport(delegation, in: inbox)
        }.value
        // The live tiles after the reads: unchanged storage keeps the lookup, a change looks up again.
        let current = reads.follow(workspaceSessions) ? session : reads.session(worker)
        guard current.map(SessionGoalBinding.init) == session.map(SessionGoalBinding.init),
              current?.effectiveHistoryAccountID == session?.effectiveHistoryAccountID,
              runtimeStore.runtime(for: worker)?.lifecycle.isRunning == running else { return .wait }
        // A tile that left the workspace has no process and no readable Goal. Waiting for a state
        // that can never arrive kept its entry forever; but a lost worker whose relaunch is still to
        // come, and the grace that separates a restart from a real end, come first.
        if session != nil || running == true {
            // The tile is back or its process runs: the tile-less clock starts again on a later loss.
            CockpitWorkerLiveness.tilelessSince[worker] = nil
        }
        // Same order as before; the tile set and the running memory are built only when reached.
        if session == nil, running != true, !hasReport,
           !CockpitWorkerRecovery.awaitsRelaunch(
               worker, links: links, sessions: reads.sessionIDs, remembered: reads.remembered,
           ),
           CockpitWorkerLiveness.hasBeenTileless(worker, startedAt: startedAt) {
            return .report(.cancelled)
        }
        let handoff = handoff.flatMap { $0.intentID == "worker-handoff:" + delegation ? $0 : nil }
        let originalLaunch = originalWorkerLaunch(worker, handoff: handoff, session: session)
        let originallyGoalless = handoff?.goal == nil && originalLaunch != nil
            && originalLaunch?.launchPlan?.requestedGoalDigest == nil
        let createdAt = workerGoalInstance(originalLaunch, worker: worker, originalGoal: handoff?.goal)
        return CockpitDelegationTerminalOutcome.decide(
            reported: false, hasReport: hasReport, goal: (
                goal?.state.rawValue,
                goal?.objective,
                goal?.native?.createdAt,
            ), originalGoal: (handoff?.goal, createdAt), originallyGoalless: originallyGoalless,
            processRunning: running, stopped: stopped, overdue: overdue,
        )
    }

    /// The notice for an ended worker: the summary plus the relaunch reason plus the note that the
    /// delegation's waiting inputs fall away. Composed in one place so the decision path stays short.
    private static func endedNotice(
        summary: String, delegationID: String, worker: SessionID?, links: CockpitWorkerLinks,
    ) -> String {
        var notice = summary
        if let reason = CockpitWorkerRetention.lastReason[delegationID], reason.hasPrefix("Neustart") {
            notice += " " + reason
        }
        if let worker, links.inputs[worker]?.isEmpty == false {
            notice += " " + String(localized: waitingInputsRetired, bundle: .main)
        }
        return notice
    }

    private func finishEndedWorker(
        _ decision: CockpitDelegationTerminalOutcome.Decision, link: WorkerLink, in inbox: DelegationInbox,
        links: CockpitWorkerLinks,
    ) {
        let outcome: DelegationOutcome
        switch decision {
        case .wait: return
        case .missingHandback:
            NativeInputHolds.note(
                link.parent,
                "Delegation \(link.delegationID): natives Goal abgeschlossen; formaler Handback nicht belegt.",
            )
            return
        case let .report(value): outcome = value
        }
        let summary = outcome == .timeout
            ? String(
                localized: "Der Worker hat sein Zeitlimit überschritten, ohne ein Ergebnis zu melden.",
                bundle: .main,
            )
            : String(localized: "Der Worker wurde ohne Ergebnis beendet.", bundle: .main)
        let worker = links.worker(for: link.delegationID)
        let notice = Self.endedNotice(
            summary: summary, delegationID: link.delegationID, worker: worker, links: links,
        )
        do {
            try inbox.submit(DelegationReport(
                delegationID: link.delegationID, summary: notice, outcome: outcome, path: Self.place(of: link),
            ))
            // The notice is out: the entry did its duty, and the next pass may retire it.
            if let worker {
                links.finish(worker, outcome: outcome)
                CockpitWorkerLiveness.tilelessSince[worker] = nil
            }
        } catch {
            CockpitOrchestrationLog.logger.error("Worker end report not persisted; original link remains open")
        }
    }

    private func originalWorkerLaunch(
        _ worker: SessionID, handoff: WorkerHandoffBinding?, session: WorkspaceSession?,
    ) -> NativeInstructionReceipt? {
        if let handoff, let session,
           let launch = NativeInstructionJournal.shared
           .records[handoff.intentID]?.receipt,
           let plan = launch.launchPlan,
           plan.handoffID == handoff.intentID,
           launch.target.sessionID == worker,
           Self.continuesLaunch(session, launch: launch),
           launch.nativeTurnID != nil, launch.launchState == .bound,
           [.accepted, .resultSubmitted, .verified]
           .contains(launch.phase) {
            return launch
        }
        return nil
    }

    private func workerGoalInstance(
        _ originalLaunch: NativeInstructionReceipt?, worker: SessionID, originalGoal: String?,
    ) -> Int64? {
        var originalGoalInstances = Set<Int64>()
        if let launch = originalLaunch, let plan = launch.launchPlan, let original = originalGoal,
           plan.requestedGoalDigest == Self.nativeInstructionPayloadDigest(
               payloadIdentity: "worker-goal/v1",
               text: original,
           ) {
            if let observed = launch.goalObservation,
               observed.objectiveDigest == CockpitNativeGoalInstruction.objectiveDigest(original) {
                originalGoalInstances.insert(observed.createdAt)
            }
            // A parent task or merely same-named task cannot bind the child Goal.
            if let decisionID = plan.decisionID,
               let decision = orchestration?.state.journal.first(where: { $0.actionID == decisionID }),
               decision.target.sessionID == worker, decision.target.accountID == launch.target.accountID,
               decision.target.projectID == launch.target.projectID,
               decision.target.threadID == launch.observedThreadID,
               let createdAt = decision.nativeGoalCreatedAt,
               let task = orchestration?.state.tasks.first(where: { $0.id == decision.taskID }),
               task.responsibleSession == decision.target, task.source.kind == .nativeGoal,
               task.source.goal == original, task.source.nativeGoalCreatedAt == createdAt {
                originalGoalInstances.insert(createdAt)
            }
        }
        return originalGoalInstances.count == 1 ? originalGoalInstances.first : nil
    }
}
