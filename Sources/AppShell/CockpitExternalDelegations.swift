import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI
import ProjectFeature

/// `cockpit_delegate` from an agent outside the Cockpit, such as a CLI in a terminal that has no
/// tile: nothing to guess a requester from. Its worker starts in the registered project whose
/// folder the request names exactly (its target_project, else its cwd), through the coordinator's
/// own worker start, the automatic approval rule and the global stop. The declared agent ID grants
/// nothing; it only binds the receipt, which `cockpit_delegation_status` reads. Without automatic
/// approval nothing starts: there is no session to ask, so the request is declined with its reason
/// noted in the chat.
extension CockpitRootView {
    /// A request without a session: from an agent outside the Cockpit it is planned here, any other
    /// one has no recognizable session and is declined in its receipt and the coordinator chat.
    func planExternalDelegationOrLog(_ request: DelegationRequest) async {
        guard request.externalAgentID != nil, request.sessionID == nil else {
            return await declineUnattributedDelegation(request)
        }
        await planExternalDelegation(request)
    }

    func planExternalDelegation(_ request: DelegationRequest) async {
        let inbox = DelegationInbox.standard
        guard delegationStillNeedsPlanning(request.id, in: inbox) else { return }
        var receipt = ExternalDelegationReceipt(request: request)
        let decline = { (reason: String) in
            guard delegationStillNeedsPlanning(request.id, in: inbox) else { return }
            receipt.state = .declined
            receipt.reason = reason
            Self.saveExternalReceipt(&receipt, in: inbox)
            CockpitOrchestrationLog.logger.notice(
                "external delegation \(request.id, privacy: .public) declined: \(reason, privacy: .public)",
            )
        }
        let target: (agent: String, project: PersistedProject, action: OrchestratorAction)
        do {
            target = try await externalDelegationTarget(request)
            // TC#169: only a named ticket binds here; without one an external request stays as it was.
            try await admitBoardTicket(request, projectID: target.project.id, lead: nil)
        } catch {
            return decline(error.localizedDescription)
        }
        guard delegationStillNeedsPlanning(request.id, in: inbox) else { return }
        let (agent, project, initialAction) = target
        guard externalDelegationIsApproved(initialAction, request: request) else {
            await orchestration?.noteInChat(String(
                localized: "Externer Auftrag \(request.id) von \(agent) nicht gestartet: Freigabe nötig.",
                bundle: .main,
            ))
            return decline(String(
                localized: "Externe Aufträge starten nur mit automatischer Freigabe; dieser braucht deine Freigabe.",
                bundle: .main,
            ))
        }
        do {
            try await launchApprovedExternalDelegation(
                request: request, agent: agent, project: project, action: initialAction, receipt: receipt, inbox: inbox,
            )
        } catch {
            return decline(error.localizedDescription)
        }
    }

    /// The declared agent, the registered project an external request may start in and its worker
    /// action, bound to the account asked for.
    private func externalDelegationTarget(
        _ request: DelegationRequest,
    ) async throws -> (agent: String, project: PersistedProject, action: OrchestratorAction) {
        // `board-start` is the user's own click alone; a file that only claims it starts nothing (TC#36).
        guard let agent = request.externalAgentID, ExternalDelegationReceipt.isValidAgentID(agent),
              !CockpitBoardStart.isUnclicked(request, planning: true) else {
            throw ExternalDelegationRefusal(String(localized: "Die external_agent_id ist ungültig.", bundle: .main))
        }
        let project = try Self.externalDelegationProject(for: request, in: projectController.listedProjects)
        // Before any account choice, worktree or file lease: a stopped project starts nothing.
        guard !CockpitScopeStopLatch.shared.isStopped(project: project.id) else {
            throw ExternalDelegationRefusal(String(
                localized: "Projekt \(project.name) ist gestoppt; nichts angelegt. Erst den Stopp aufheben.",
                bundle: .main,
            ) + " " + CockpitScopeStopError.scopeStopped.localizedDescription)
        }
        guard !CockpitDelegationFailures.isStale(request) else {
            throw ExternalDelegationRefusal(String(localized: "Der Auftrag ist veraltet.", bundle: .main))
        }
        let coordinator = orchestration?.state.settings.modelStrategy.selection?.effectiveProvider
        let action = Self.externalWorkerAction(request, project: project, coordinator: coordinator)
        try await checkExternalWriterAdmission(action, request: request, project: project)
        return (agent, project, action)
    }

    /// A named target_project wins over the caller's cwd and takes the same check; it is never
    /// dropped in favour of the cwd's project (9a5cbf82 started in projectx instead, 20.10.2026).
    static func externalDelegationProject(
        for request: DelegationRequest, in projects: [PersistedProject],
    ) throws -> PersistedProject {
        if let target = request.targetProject {
            guard let project = externalDelegationProject(target, in: projects) else {
                throw ExternalDelegationRefusal(String(
                    localized: "target_project \(target) ist kein registrierter Projektordner; nichts gestartet.",
                    bundle: .main,
                ))
            }
            return project
        }
        guard let project = externalDelegationProject(request.workingDirectory, in: projects) else {
            throw ExternalDelegationRefusal(
                String(localized: "Der cwd ist kein registrierter Projektordner.", bundle: .main),
            )
        }
        return project
    }

    /// A worker's result reaches its external requester as part of the receipt, once; repeated
    /// reports and delegations of sessions leave every receipt as it is.
    func recordExternalReport(_ report: DelegationReport) {
        let inbox = DelegationInbox.standard
        guard var receipt = inbox.agentReceipt(id: report.delegationID), receipt.record(report) else { return }
        Self.saveExternalReceipt(&receipt, in: inbox)
        settleExternalJev(receipt)
        CockpitOrchestrationLog.logger.notice("external delegation \(report.delegationID, privacy: .public) reported")
        if receipt.requesterAccepts == true {
            let kept = receipt
            Task { @MainActor in informLeadOfKeptAcceptance(report, receipt: kept) }
        }
    }

    /// TC#196, part 3: with `keep_acceptance` the requester accepts and integrates, yet the project's lead hears of
    /// the result once (on the first record of the report), as information only. Nothing sets `leadAskedAt`, so
    /// the lead gets no acceptance duty and `acceptedWithoutIntegration` stays as it is.
    func informLeadOfKeptAcceptance(_ report: DelegationReport, receipt: ExternalDelegationReceipt) {
        guard let project = externalReportProject(receipt), let binding = orchestration?.projectLead(for: project),
              let lead = projectLeadSession(binding),
              // Once per report kind: a stop's report, and the real report that may replace it later.
              CockpitKeptAcceptanceNotes.sent.insert(
                  report.delegationID + (ExternalDelegationReceipt.isStopEndReport(report) ? "#stop" : "#report"),
              ).inserted else { return }
        let text = BoardKeptAcceptanceNotice.text(
            delegationID: report.delegationID, agent: receipt.externalAgentID,
            outcome: (report.outcome ?? .success).rawValue, summary: report.summary, path: report.path,
        )
        CockpitWorkerLinks.shared.queue(text, for: lead.id, sender: .cockpit)
        wakeSleepingTargetForDelivery(lead.id)
        CockpitOrchestrationLog.logger.notice(
            "external delegation \(report.delegationID, privacy: .public): kept acceptance noted to the lead",
        )
    }

    func startExternalWorker(
        _ action: OrchestratorAction, receipt: ExternalDelegationReceipt, inbox: DelegationInbox,
        request: DelegationRequest, project: PersistedProject,
    ) async {
        var action = action
        var receipt = receipt
        var choice = ExternalJevChoice(recommendation: .init(state: .unavailable))
        do {
            let permit = try CockpitScopeStopLatch.shared.requireWorkAllowed(session: nil, project: project.id)
            choice = await recommendExternalModel(&action, request: request, project: project)
            if let route = await routeExternalByClass(
                &action, request: request, project: project, jev: choice.recommendation,
            ) {
                Self.noteExternalClassRoute(route, on: &choice)
                receipt.provider = action.provider
            }
            guard CockpitDelegationDeferrals.mayLaunch(inbox.agentReceipt(id: receipt.id)) else { return }
            receipt.jevRecommendation = choice.recommendation
            let worker = try await startWorker(action, origin: nil, delegationID: receipt.id, launchPermit: permit)
            linkExternalWorker(worker, action: action, request: request, delegation: receipt.id, project: project.id)
            guard CockpitDelegationDeferrals.mayLaunch(inbox.agentReceipt(id: receipt.id)) else { return }
            recordExternalJevEffect(choice, started: true)
            receipt.state = .started
            receipt.sessionID = worker.rawValue.uuidString
            observeExternalWorker(worker, into: &receipt)
            Self.saveExternalReceipt(&receipt, in: inbox)
            CockpitOrchestrationLog.logger.notice("external delegation \(receipt.id, privacy: .public) started")
            await followExternalWorker(worker, receipt: receipt, inbox: inbox)
        } catch {
            guard CockpitDelegationDeferrals.mayLaunch(inbox.agentReceipt(id: receipt.id)) else { return }
            // Declined only when no worker process provably started; otherwise the journal keeps it unknown.
            recordExternalJevEffect(choice, started: false)
            receipt.state = await Self.externalStartEnd(receipt.id, journal: .shared)
            receipt.reason = error.localizedDescription
            Self.saveExternalReceipt(&receipt, in: inbox)
            CockpitOrchestrationLog.logger.error(
                "external delegation \(receipt.id, privacy: .public) start: \(error, privacy: .public)",
            )
        }
    }

    /// The worker's thread exists only once its CLI started; its receipt follows it for a while.
    func followExternalWorker(
        _ worker: SessionID, receipt: ExternalDelegationReceipt, inbox: DelegationInbox,
    ) async {
        var followed = receipt
        for _ in 0 ..< 36 where followed.threadID == nil {
            try? await Task.sleep(for: .seconds(5))
            observeExternalWorker(worker, into: &followed)
        }
        // Minutes passed: what was observed joins the receipt as it is now, it never replaces it.
        guard var current = inbox.externalReceipt(id: receipt.id), current.state == .started else { return }
        current.threadID = followed.threadID ?? current.threadID
        current.accountID = followed.accountID ?? current.accountID
        current.provider = followed.provider ?? current.provider
        current.model = followed.model ?? current.model
        current.reasoning = followed.reasoning ?? current.reasoning
        current.reason = current.reason ?? followed.reason
        Self.saveExternalReceipt(&current, in: inbox)
    }

    private func observeExternalWorker(_ worker: SessionID, into receipt: inout ExternalDelegationReceipt) {
        guard let session = workspaceSessions.first(where: { $0.id == worker }) else { return }
        receipt.threadID = session.threadID
        receipt.accountID = session.accountID.rawValue.uuidString
        receipt.reason = receipt.reason ?? CockpitAutomaticAccountSelection.substitutions
            .removeValue(forKey: receipt.id)
        receipt.provider = session.isClaudeSession ? "claude" : receipt.provider
        receipt.model = session.model
        receipt.reasoning = session.reasoning
    }
}

/// Delegations whose kept-acceptance result the lead heard of in this run (TC#196).
@MainActor
enum CockpitKeptAcceptanceNotes {
    static var sent = Set<String>()
}

/// Why an external request does not start; its text goes into the receipt.
struct ExternalDelegationRefusal: LocalizedError {
    let reason: String

    init(_ reason: String) {
        self.reason = reason
    }

    var errorDescription: String? {
        reason
    }
}
