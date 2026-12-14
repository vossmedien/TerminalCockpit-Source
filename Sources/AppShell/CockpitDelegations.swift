import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature
import SessionFeature

extension CockpitRootView {
    /// Requests from the Cockpit MCP tool. Reports have their own existing maintenance slot.
    func runDelegationCycle() async {
        if orchestration?.actionHandler == nil {
            installOrchestratorActions()
        }
        orchestration?.refreshCockpitInventory = { identities in
            await freshCockpitInventory(for: identities)
        }
        let inbox = DelegationInbox.standard
        // The launch hold claims, plans, recovers, replays and delivers nothing; every file stays put,
        // except the request of the user's own "Starten" click in this run (a single action, AC-S5).
        guard !recoveryDecisionGate.holdsAutomaticWork else {
            await planClickedDelegationsUnderHold(in: inbox)
            return
        }
        // Bootstrap assigns sessions independently. Rebinding retained runtimes has its own
        // single-flight slot, so one slow native config read cannot hold inbox delivery.
        CockpitQuestionLoop
            .runDetached("delegation-launch-reconcile") { await runDelegationLaunchReconciliationCycle(inbox: inbox) }
        CockpitQuestionLoop
            .runDetached("delegation-state-reconcile") { await runDelegationStateReconciliation(inbox: inbox) }
        // Requests an earlier run took but never decided come first, under their own IDs.
        CockpitLoopSlotWatchdog.step("recoverInterruptedDelegations")
        let recovered = await recoverInterruptedDelegations(in: inbox) + dueDeferredDelegations()
        CockpitLoopSlotWatchdog.step("takeRequests")
        // A higher project's order is planned first (17.11.2026); equal levels keep this sequence.
        let requests = await byProjectPriority(recovered + takeNewDelegationRequests(from: inbox))
        // The full all-tile inventory is expensive at large workspace sizes. Interactive chat
        // and session requests refresh on demand; only new delegations need it here.
        if let orchestration, orchestration.cockpitInventory.isEmpty || !requests.isEmpty {
            orchestration.cockpitInventory = cockpitInventory() + cockpitInternalInventory()
        }
        for request in requests {
            // A central planning turn cannot hold the intake slot needed by an independent lead.
            CockpitQuestionLoop.runDetached("delegation-" + request.id) {
                await planClaimedDelegation(request, in: inbox)
            }
        }
        confirmCodexTrustInProjects()
        deliverQueuedInputs()
        scheduleDelegationHousekeeping()
    }

    /// Under the launch hold only the user's own "Starten" clicks of this run, new or interrupted.
    private func planClickedDelegationsUnderHold(in inbox: DelegationInbox) async {
        let ids = CockpitUserStartedDelegations.all
        guard !ids.isEmpty else { return }
        await discoverInterruptedDelegations(in: inbox)
        let taken = await Task.detached(priority: .utility) { inbox.takeRequests(ids: ids) }.value
        let clicked = takeInterruptedClickedDelegations(ids) + taken
        guard !clicked.isEmpty else { return }
        orchestration?.cockpitInventory = cockpitInventory() + cockpitInternalInventory()
        // The hold reads no Claude `/usage` itself; an unknown quota would refuse subscription accounts.
        await CockpitUsageBridge.shared.refreshNow()
        for request in clicked {
            CockpitQuestionLoop.runDetached("delegation-" + request.id) {
                await planClaimedDelegation(request, in: inbox)
            }
        }
    }

    private func planClaimedDelegation(_ request: DelegationRequest, in inbox: DelegationInbox) async {
        guard CockpitDelegationDeferrals.inFlight.insert(request.id).inserted else { return }
        beginAccountChoice(request)
        defer {
            CockpitDelegationDeferrals.inFlight.remove(request.id)
            CockpitAccountSelection.undecided[request.id] = nil
        }
        CockpitDelegationDeferrals.claimed[request.id] = nil
        guard CockpitDelegationDeferrals.discarded.remove(request.id) == nil,
              delegationStillNeedsPlanning(request.id, in: inbox) else { return }
        // Dependency waiting is durable state, not a failed/interrupted model turn.
        if request.hasDependencyPlan {
            CockpitDelegationRecovery.replanning.remove(request.id)
        } else {
            await beginRecoveredPlanning(request, in: inbox)
        }
        if await plansAfterContinues(request, inbox: inbox) {
            await planDelegation(request)
        }
        guard CockpitDelegationDeferrals.waiting[request.id] == nil else { return }
        await Task.detached(priority: .utility) { inbox.finishPlanning(request.id) }.value
    }

    /// Taking a request deletes its file: under the launch hold nothing is taken.
    func takeNewDelegationRequests(from inbox: DelegationInbox) async -> [DelegationRequest] {
        guard !recoveryDecisionGate.holdsAutomaticWork else { return [] }
        return await Task.detached(priority: .utility) { inbox.takeRequests() }.value
    }

    /// A slow delegation plan must not withhold another project's result from its original parent.
    /// Returns true while a report or its acknowledgement is open (`CockpitControlSlots`).
    @discardableResult
    func runWorkerReportCycle() async -> Bool {
        guard isPrimaryWindow, !CockpitRunningSessionMemory.isTerminating else { return true }
        // Under the launch hold only the reports of the user's own board starts are delivered.
        let held = recoveryDecisionGate.holdsAutomaticWork
        let userStarted = CockpitUserStartedDelegations.all
        guard !held || !userStarted.isEmpty else { return true }
        configureNativeInstructionAuthorization(namespace: "worker-report") { await authorizeWorkerReport($0) }
        configureLeadHandbackObservation()
        configureExternalReportLeadAuthorization()
        let inbox = DelegationInbox.standard
        if !held {
            await restoreQuarantinedWorkerReports(in: inbox)
        }
        // Whether a report is an external agent's is read here too, not from its receipt file on the
        // main thread for every pending report on every tick (sample of build 1616: ~0.5 %).
        let reports = await Task.detached(priority: .utility) {
            inbox.pendingReports().filter { !held || userStarted.contains($0.report.delegationID) }
                .map { ($0, inbox.agentReceipt(id: $0.report.delegationID) != nil) }
        }.value
        if !held {
            CockpitReportRetryBackoff.retain(Set(reports.map(\.0.id)))
        }
        for (report, external) in reports where CockpitReportRetryBackoff.isDue(report.id) {
            _ = Self.takeCorrectionReport(report, in: inbox) // TC#253; only a session receipt's report.
            CockpitLoopSlotWatchdog.step("deliverWorkerReport \(report.report.delegationID)")
            await deliverWorkerReport(report, in: inbox, external: external)
            CockpitReportRetryBackoff.noteAttempt(report.id)
        }
        guard !held else { return !reports.isEmpty }
        CockpitLoopSlotWatchdog.step("reconcileGlobalWorkerReportAcknowledgements")
        await reconcileGlobalWorkerReportAcknowledgements(in: inbox)
        deliverQueuedInputs()
        return !reports.isEmpty || orchestration?.pendingWorkerReportAcknowledgements.isEmpty == false
    }

    /// TC#253: a correction file taken over like the first report; one already taken closes no newer round.
    static func takeCorrectionReport(
        _ pending: PendingDelegationReport, in inbox: DelegationInbox, links: CockpitWorkerLinks = .shared,
    ) -> Int? {
        let (report, id) = (pending.report, pending.report.delegationID)
        guard pending.id.hasPrefix("report-\(id)-correction-"),
              var receipt = inbox.sessionReceipt(id: id), receipt.state == .reported else { return nil }
        var round = pending.id.split(separator: "-").last.flatMap { Int($0.dropLast(5)) } ?? 0
        if receipt.cost?.leadDecision == LeadHandbackDecision.Outcome.changesRequested.rawValue,
           !externalReportMatches(report, receipt: receipt), let open = receipt.cost?.correctionRounds {
            (receipt.report, round) = (nil, open); receipt.cost?.leadDecision = nil // Closed until a new decision.
            guard receipt.record(report), (try? inbox.save(receipt)) != nil else { return nil }
        }
        guard externalReportMatches(report, receipt: receipt), let taken = receipt.report else { return nil }
        if let worker = links.worker(for: id), var link = links.links[worker], link.reported,
           (link.reportedAt ?? .distantPast) < taken.reportedAt { // Its delivery marks the link again.
            link.reported = false
            links.link(worker, link)
        }
        return WorkerResultMessage.noteCorrectionRound(round, delegationID: id, summary: report.summary)
    }

    /// Codex asks once per folder whether to trust it, also in a worktree the Cockpit created for
    /// a registered project; "Trust and continue" is preselected, so Return confirms it.
    private func confirmCodexTrustInProjects() {
        for session in workspaceSessions where session.receivesCodexTrustConfirmation {
            guard isInsideTrustedRoot(session.path),
                  let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle, lifecycle.isRunning,
                  WorkerInputReadiness.isCodexTrustPrompt(lifecycle.currentViewportText)
            else { continue }
            CockpitOrchestrationLog.logger.notice("confirming codex trust for \(session.project, privacy: .public)")
            try? lifecycle.send(Data("\r".utf8))
        }
    }

    /// Remembered per path (see `CockpitWorktreeResolution.covers`): the idle tick no longer
    /// normalizes every session path against the registrations.
    private func isInsideTrustedRoot(_ path: String) -> Bool {
        let projects = projectController.projects
        return CockpitWorktreeResolution.covers(path: path, roots: projects.map(\.canonicalPath)) {
            projects.contains { path.hasPrefix($0.canonicalPath) }
                || CockpitWorktrees.projectID(containing: path) != nil
        }
    }

    /// The coordinator plans the worker; the plan waits for the user's approval.
    private func planDelegation(_ request: DelegationRequest) async {
        guard let requester = requester(of: request), orchestration != nil else {
            // An agent outside the Cockpit has no session; its request is planned on its own.
            return await planExternalDelegationOrLog(request)
        }
        let title = "\(requester.project) · \(requester.session)"
        guard !dropsDelegation(request, requester: requester) else { return }
        CockpitOrchestrationLog.logger
            .notice("delegation \(request.id, privacy: .public) from \(title, privacy: .public)")
        guard await !forwardsDelegationToProjectLead(request, requester: requester),
              !refusesForeignTarget(request, requester: requester) else { return }
        if await planProjectLeadDelegation(request, requester: requester, title: title) {
            return
        }
        guard let (result, initialAction) = await coordinatorPlan(request, requester: requester, title: title)
        else { return }
        guard delegationStillNeedsPlanning(request.id) else { return }
        var action = initialAction
        action.link = "diese"
        guard placeDelegation(&action, request: request, requester: requester) else { return }
        action.adoptRequestTerms(of: request)
        do {
            try await bindSessionDelegation(&action, request: request, requester: requester)
        } catch {
            guard delegationStillNeedsPlanning(request.id) else { return }
            declineDelegation(request.id, requester: requester.id, reason: error.localizedDescription)
            return
        }
        guard delegationStillNeedsPlanning(request.id) else { return }
        await routeSessionDelegationByClass(&action, request: request, requester: requester)
        withdrawSupersededDelegations(of: requester.id, except: request.id)
        let pending = PendingDelegation(
            id: request.id, requester: requester.id, requesterTitle: title, task: request.task, action: action,
            answer: result.answer,
        )
        CockpitWorkerLinks.shared.addApproval(pending)
        await approveManagedDelegationIfAllowed(pending, reason: request.reason)
    }

    /// "ja" starts the planned worker, a provider name starts it with that provider, else it is declined.
    func answerDelegation(_ id: String, text: String) {
        guard var pending = CockpitWorkerLinks.shared.takeApproval(id) else { return }
        guard delegationStillNeedsPlanning(id) else { return }
        let reply = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let provider = ["deepseek", "codex", "claude"].first(where: { reply.contains($0) }) {
            if pending.action.provider != provider {
                // The class route bound account, model and effort to the planned provider; the new one picks its own.
                (pending.action.account, pending.action.model, pending.action.reasoning) = (nil, nil, nil)
            }
            pending.action.provider = provider
        } else if !["ja", "ok", "freigeben", "yes", "start"].contains(where: { reply.hasPrefix($0) }) {
            // Its plan no longer holds an account (TC#139: an OpenCode plan holds its account for others).
            CockpitWorkerPlans.chosen[id] = nil
            settleDelegationReceipt(
                id, state: .declined, reason: String(localized: "Vom Nutzer abgelehnt.", bundle: .main),
            )
            Task {
                let notice = "[Cockpit] Der Nutzer hat die Delegation \(id) abgelehnt; " + declinedDelegationNextStep(
                    pending.requester, fallback: "erledige den Teil selbst oder frag nach.",
                )
                try? await sendCockpitNotice(notice, to: pending.requester)
            }
            return
        }
        Task {
            // Started work is never planned again after a restart: its receipt leaves "received" first.
            let inbox = DelegationInbox.standard
            guard delegationStillNeedsPlanning(id, in: inbox) else { return }
            do {
                _ = try await startApprovedDelegation(pending)
            } catch {
                if deferDependencyApproval(pending, error: error) {
                    return
                }
                // A refusal before the approval leaves `received`, which nothing else would ever end.
                let receipt = inbox.sessionReceipt(id: id)
                guard CockpitDelegationDeferrals.mayLaunch(receipt) || CockpitDelegationDeferrals.mayPlan(receipt)
                else { return }
                declineDelegation(id, requester: pending.requester, reason: error.localizedDescription)
            }
        }
    }

    var delegationQuestions: [CockpitQuestion] {
        CockpitWorkerLinks.shared.approvals.map { pending in
            let provider = WorkerProvider(pending.action.provider)?.title ?? pending.action.provider ?? "-"
            let task = pending.action.task ?? pending.task
            let text = [
                String(localized: "Möchte an \(provider) abgeben: \(task)", bundle: .main),
                pending.action.contract.map { WorkerBrief.contractSection($0, task: task) }
                    ?? String(
                        localized: "Vertrag fehlt: Abnahmekriterien, Dateien und Stopp sind nicht benannt.",
                        bundle: .main,
                    ),
                String(localized: "Orchestrator: \(pending.answer)", bundle: .main),
                String(
                    localized: "Antworte mit „ja“, „nein“ oder einem Anbieter (DeepSeek, Codex, Claude).",
                    bundle: .main,
                ),
            ].joined(separator: "\n\n")
            return CockpitQuestion(
                sessionID: pending.requester, project: pending.requesterTitle, question: text,
                route: .delegation(pending.id),
            )
        }
    }

    static func place(of link: WorkerLink) -> String? {
        link.worktree.map { worktree in link.branch.map { "\(worktree) (Branch \($0))" } ?? worktree }
    }
}

extension WorkspaceSession {
    /// Only a Codex-family tile gets the trust Return: on OpenCode or Antigravity it could answer an open form.
    @MainActor var receivesCodexTrustConfirmation: Bool {
        providerDescriptor.confirmsCodexTrustDialog
    }
}
