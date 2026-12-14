import BoardFeature
import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature

/// `cockpit_lead_decision` (#26): the bound lead records its acceptance decision without the native
/// review envelope. A Claude lead's answer cannot be read back from a native turn, and a closed
/// original worker failed the full handback authority forever; recording a decision needs neither.
/// Forwarding to a live original worker stays on the existing handback path.
extension CockpitRootView {
    /// `executeLeadDecision` after the live check (`CockpitLeadDecisionProofs.swift`); nil when recorded or already
    /// recorded with the same outcome, otherwise why not.
    func executeCheckedLeadDecision(_ input: InboxLeadDecision, caller: String) async -> String? {
        guard caller.hasPrefix("session:"), let uuid = UUID(uuidString: String(caller.dropFirst("session:".count))),
              let controller = orchestration else { return LeadDecisionRefusal.foreignLead.localizedDescription }
        do {
            let observed = try await openLeadHandback(for: input, controller: controller)
            let rebound = (try? reboundLeadHandback(observed)) ?? observed
            guard let binding = controller.projectLead(for: rebound.lead.identity.projectID),
                  let lead = projectLeadSession(binding), lead.path == rebound.lead.workingDirectory,
                  validProjectLeadChat(binding) else { throw LeadDecisionRefusal.foreignLead }
            // A stored merge conflict is recomputed against a moved target before it may refuse.
            let receipt = input.outcome == .accepted ? await Self.refreshedLeadHandbackPrecheck(rebound) : rebound
            if let refusal = Self.acceptanceRefusal(
                input, receipt: receipt, mode: controller.state.settings.effectiveSpendingMode,
            ) {
                return refusal.localizedDescription
            }
            let decision = try await Self.decided(input, receipt: receipt, caller: uuid, lead: binding) // TC#400
            // TC#202: a named ticket is reserved before anything is recorded; a refusal binds and decides nothing.
            let id = rebound.delegationID
            let ticket = try await reserveLateBoardTicket(input, of: id, in: binding.projectID, lead: uuid.uuidString)
            do {
                if let decision {
                    try await applyLeadHandbackDecision(decision, receipt: receipt)
                } else {
                    await projectLeadHandbackDecision(receipt) // Idempotent: settles the entry again.
                }
            } catch { releaseLateBoardTicket(ticket, of: id); throw error }
            CockpitOrchestrationLog.logger.notice("""
            lead decision \(input.outcome.rawValue, privacy: .public) recorded for \
            \(receipt.delegationID, privacy: .public) by \(uuid.uuidString, privacy: .public)
            """)
            CockpitLeadHandbackObservation.signal()
            noteLeadReviewCost(delegation: rebound.delegationID, lead: lead)
            return nil
        } catch LeadDecisionRefusal.notFound {
            return await textOnlyLeadDecision(input, controller: controller, caller: uuid)
        } catch let refusal as LeadDecisionRefusal {
            return refusal.localizedDescription
        } catch let refusal as BoardTicketRefusal {
            return refusal.text
        } catch {
            return "Entscheidung nicht hinterlegt: \(String(describing: error).prefix(400))"
        }
    }

    /// No handback: a text-only report; a named ticket is reserved first and released on a refusal.
    private func textOnlyLeadDecision(
        _ input: InboxLeadDecision, controller: OrchestrationController, caller: UUID,
    ) async -> String? {
        // TC#170: a correction on a foreign delegation the lead was asked to accept must reach its worker; without
        // an open, linked worker tile nothing is recorded, so the receipt never says `done` without effect.
        let correction = Self.foreignCorrection(input, inbox: .standard).flatMap { receipt in
            receipt.projectID.flatMap(UUID.init(uuidString:))
                .flatMap { controller.projectLead(for: ProjectID(rawValue: $0))?.sessionID.rawValue } == caller
                ? receipt : nil
        }
        let worker = correction.flatMap(foreignCorrectionWorker)
        if let correction, worker == nil {
            return Self.correctionWorkerMissing(correction)
        }
        let (ticket, ticketRefusal) = await textOnlyLateTicket(input, controller: controller, caller: caller)
        if let ticketRefusal {
            return ticketRefusal
        }
        let refusal = await Self.recordTextOnlyDecision(input, controller: controller, caller: caller.uuidString)
        if let id = input.delegationID, controller.plannedDelegationIntakes?.contains(id) == true {
            DelegationIntakeReconciliation.retry() // A decided intake that did not move is retried.
        }
        Task { await reconcileDecidedDelegationIntakes() }
        if refusal != nil {
            releaseLateBoardTicket(ticket, of: input.delegationID ?? "")
        } else if let correction, let worker, await !deliverLeadCorrection(input, of: correction.id, to: worker) {
            // Recorded, so the ticket stays; the lead still learns that the worker did not get it.
            return "Korrektur verbucht, aber nicht zugestellt: Die Eingabewarteschlange der Worker-Kachel "
                + "\(worker.id.rawValue.uuidString) nahm sie nicht an. Sie per cockpit_note an den Worker geben."
        } else if let own = CockpitLeadOwnCorrection.worker(input) {
            await wakeOwnCorrectedWorker(input, worker: own.id, link: own.link) // TC#421
        }
        return refusal
    }

    /// SPAR-AC-7: the lead's own review cost is measured from the lead session's recorded use and
    /// noted on the delegation. A value that was not measured stays "not measured", never a zero.
    private func noteLeadReviewCost(delegation: String, lead: WorkspaceSession) {
        guard let report = CockpitSessionUsage.shared.reports[lead.id] else { return }
        // The review's own use, not the lead session's cumulative total: the difference since the
        // handback arrived (review 5, point 14).
        guard let tokens = CockpitLeadReviewCost.takeDelta(for: lead.id, tokens: report.usage.total),
              tokens > 0 else { return }
        let inbox = DelegationInbox.standard
        Task.detached(priority: .utility) {
            inbox.noteSessionReviewCost(id: delegation, costUSD: nil, tokens: tokens)
        }
    }

    /// A text-only report (Claude or OpenCode worker) is measured, nothing is forwarded. Its plan intake then
    /// follows the decision (TC#135), so an acceptance releases `depends_on` successors and the archive takes it.
    static func recordTextOnlyDecision(
        _ input: InboxLeadDecision, controller: OrchestrationController, caller: String,
        inbox: DelegationInbox = .standard,
    ) async -> String? {
        let refusal = textOnlyDecision(
            input, caller: caller, inbox: inbox,
            saving: controller.state.settings.effectiveSpendingMode == .saving,
            projects: (controller.state.settings.projectLeads ?? []).map(\.projectID),
        ) { controller.projectLead(for: $0)?.sessionID.rawValue.uuidString }
        if refusal == nil, let id = input.delegationID {
            await settleDelegationIntake(id, controller: controller, inbox: inbox, lead: caller)
        }
        return refusal
    }

    /// Records a text-only decision once the caller is the deciding project's lead (`lead` names its session);
    /// nil when recorded, otherwise why not. The deciding inputs come from `textOnlyDecider`. In the saving mode
    /// the delegation's own measured rounds count against the budget, a board start's on its receipt as well:
    /// a third correction is refused. The everyday mode keeps its unchanged behaviour. A ticket verdict (TC#258)
    /// takes any current project lead of `projects` and decides no delegation.
    static func textOnlyDecision(
        _ input: InboxLeadDecision, caller: String, inbox: DelegationInbox, saving: Bool = false,
        projects: [ProjectID] = [], lead: (ProjectID) -> String?,
    ) -> String? {
        if input.isTicketVerdict {
            return ticketVerdictRefusal(input, caller: caller, leads: projects.compactMap(lead))
        }
        guard input.workPackageID == nil, let id = input.delegationID else {
            return LeadDecisionRefusal.notFound.localizedDescription
        }
        // TC#170: a foreign delegation names its holder instead of the bare "no open acceptance".
        let notFound = foreignHolder(id, caller: caller, inbox: inbox, lead: lead).map {
            LeadDecisionRefusal.foreign(holder: $0)
        } ?? .notFound
        guard let decider = textOnlyDecider(id, caller: caller, inbox: inbox),
              lead(decider.project)?.caseInsensitiveCompare(caller) == .orderedSame
        else { return notFound.localizedDescription }
        // The decider has checked a requester-less delegation to be the lead's alone, so its receipt is read directly.
        let receipt = decider.requester == nil ? inbox.externalReceipt(id: id) : inbox.sessionReceipt(id: id)
        if saving, input.outcome == .changesRequested,
           let refusal = AcceptanceGate.refusal(correctionRounds: receipt?.cost?.correctionRounds ?? 0) {
            return refusal.localizedDescription
        }
        if let refusal = revisionRefusal(decider.revision, decided: input.sourceRevision) {
            return refusal.localizedDescription
        }
        guard inbox.noteSessionLeadDecision(
            id: id, outcome: input.outcome, requester: decider.requester,
        ) else { return notFound.localizedDescription }
        switch input.outcome {
        case .accepted: markTextOnlyAcceptance(id)
        case .changesRequested: withdrawTextOnlyAcceptance(id)
        case .externalDeliveryGate: break
        }
        CockpitOrchestrationLog.logger.notice("""
        lead decision \(input.outcome.rawValue, privacy: .public) measured for \
        \(id, privacy: .public) without handback
        """)
        return nil
    }

    static let ticketVerdictNeedsVisibleCheck = "Ein accepted nur mit ticket braucht eine ausgeführte, bestandene "
        + "evidence-Zeile mit „E2E:“, „Sichtbeleg:“ oder „Sichtprüfung:“ (nicht offen/ausstehend/fehlgeschlagen)."

    /// TC#258: a sweep's verdict on a ticket without a delegation is recorded on the desk alone, where the board
    /// reads it (`CockpitBoardLeadDecisions.ticketVerdict`); nothing else is decided, measured or released. Only a
    /// current project lead records it; which repository's ticket it lifts, its commit decides (merged in that
    /// repository's folder, `CockpitBoardEvidenceCollector`). Nil when recorded, otherwise why not.
    static func ticketVerdictRefusal(_ input: InboxLeadDecision, caller: String, leads: [String]) -> String? {
        guard leads.contains(where: { $0.caseInsensitiveCompare(caller) == .orderedSame })
        else { return LeadDecisionRefusal.notFound.localizedDescription }
        guard input.outcome != .accepted || input.evidence.contains(where: CockpitBoardDelegationFacts.isVisibleCheck)
        else { return ticketVerdictNeedsVisibleCheck }
        CockpitOrchestrationLog.logger.notice("""
        lead verdict \(input.outcome.rawValue, privacy: .public) recorded for ticket \
        #\(input.boardIssue ?? 0, privacy: .public) at \(input.sourceRevision, privacy: .public)
        """)
        return nil
    }

    /// The lead's acceptance of a linked text worker's successful report is its acceptance: before this
    /// only the receipt held it, the link never, so `CockpitReleasedWorkers` and the rest sleep kept every
    /// accepted Claude worker's CLI with its MCP servers (25 at load 260, 22.11.2026).
    static func markTextOnlyAcceptance(_ id: String, links: CockpitWorkerLinks = .shared) {
        guard let worker = links.worker(for: id), let link = links.links[worker], link.reported,
              link.outcome == .success else { return }
        // Also when Git accepted first: the lead's follow-up note still gets its settle time.
        CockpitReleasedWorkers.acceptedAt[worker] = Date()
        if link.accepted != true {
            links.markAccepted(worker)
        }
    }

    /// A later change request takes a text acceptance back, so release and closure treat the worker as
    /// unaccepted again. A CLI the release already stopped stays stopped: like a released Codex worker,
    /// the lead reopens it (`cockpit_session_reopen`) before the correction can reach it.
    static func withdrawTextOnlyAcceptance(_ id: String, links: CockpitWorkerLinks = .shared) {
        guard let worker = links.worker(for: id), links.links[worker]?.reportsAsText == true,
              links.links[worker]?.accepted == true else { return }
        links.markAccepted(worker, false)
        CockpitReleasedWorkers.acceptedAt[worker] = nil
    }

    /// Who decides a text-only report and on what: the project whose lead decides, the requester the inbox
    /// checks, and the revision the decision must name. A linked worker: its project, the caller (the inbox then
    /// reads a session's own receipt only), no revision check. A reported board start (TC#34) or an external
    /// agent's report the Cockpit handed to the lead as text (TC#64), neither with a requesting tile or worker
    /// link: the receipt's own project, no requester (the inbox then reads only a receipt the lead alone
    /// decides) and its noted `workerCommit` ("" while none is noted, which no decision matches). A foreign
    /// or still running delegation gives nil.
    struct TextOnlyDecider: Equatable {
        let project: ProjectID
        let requester: String?
        let revision: String?
    }

    static func textOnlyDecider(
        _ id: String, caller: String, inbox: DelegationInbox = .standard,
    ) -> TextOnlyDecider? {
        if let worker = CockpitWorkerLinks.shared.worker(for: id) {
            guard let link = CockpitWorkerLinks.shared.links[worker], link.reportsAsText,
                  let project = link.projectID else { return nil }
            return TextOnlyDecider(project: project, requester: caller, revision: nil)
        }
        // A requester that keeps the acceptance (`requesterAccepts`, TC#64) is never decided by the lead.
        guard let receipt = inbox.externalReceipt(id: id), receipt.leadDecidesWithoutRequester,
              receipt.requesterAccepts != true, receipt.state == .reported,
              let project = receipt.projectID.flatMap(UUID.init(uuidString:)) else { return nil }
        return TextOnlyDecider(
            project: ProjectID(rawValue: project), requester: nil, revision: receipt.workerCommit ?? "",
        )
    }

    /// A board start binds the decision to the worker's noted commit, the one its E2E proof is read for; nil when
    /// no revision is required or the decision names exactly that commit.
    static func revisionRefusal(_ required: String?, decided: String) -> LeadDecisionRefusal? {
        guard let required, required != decided else { return nil }
        return .revision(current: required.isEmpty ? "kein Worker-Commit vermerkt" : required)
    }

    /// SPAR-AC-7: the third correction round is refused before it is recorded; the three ways out
    /// stay with the lead. The budget is part of the saving mode only (ADR 0057: the everyday mode
    /// changes nothing), and a repeated decision on the same revision is no new round.
    static func acceptanceRefusal(
        _ input: InboxLeadDecision, receipt: LeadHandbackReceipt, mode: SpendingMode,
    ) -> AcceptanceRefusal? {
        guard mode == .saving, input.outcome == .changesRequested else { return nil }
        let rounds = Self.correctionRounds(receipt)
        return AcceptanceGate.refusal(correctionRounds: rounds)
    }

    /// One round per revision the lead asked to change; repeating the same decision on the same
    /// revision stays idempotent instead of spending a second round.
    static func correctionRounds(_ receipt: LeadHandbackReceipt) -> Int {
        Set(receipt.decisions.filter { $0.outcome == .changesRequested }.map(\.sourceRevision)).count
    }

    private func openLeadHandback(
        for input: InboxLeadDecision, controller: OrchestrationController,
    ) async throws -> LeadHandbackReceipt {
        // TC#258: a ticket verdict opens no handback (matched by revision alone, it could decide a stranger's
        // delegation); as notFound it takes the text-only path, which records it as the ticket's verdict.
        guard !input.isTicketVerdict else { throw LeadDecisionRefusal.notFound }
        let observation = try await DelegationInbox.standard.completionObservation()
        var candidates = observation.handbacks + observation.settledHandbacks
        if let id = input.workPackageID {
            guard let package = controller.state.workPackages.first(where: { $0.id.rawValue == id })
            else { throw LeadDecisionRefusal.notFound }
            candidates = candidates
                .filter { package.sourceReferences.contains("worker-report-sha256:" + $0.reportDigest) }
        }
        if let delegation = input.delegationID {
            candidates = candidates.filter { $0.delegationID == delegation }
        }
        // A re-report after a correction adds a receipt per report; the reviewed revision picks one.
        let current = candidates.filter { $0.sourceRevision == input.sourceRevision }
        if !current.isEmpty {
            candidates = current
        }
        guard candidates.count <= 1 else { throw LeadDecisionRefusal.ambiguous }
        guard let receipt = candidates.first else { throw LeadDecisionRefusal.notFound }
        return receipt
    }
}
