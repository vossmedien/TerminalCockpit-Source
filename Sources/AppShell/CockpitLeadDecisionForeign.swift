import CockpitInboxFeature
import CoreDomain
import Foundation

/// TC#170: a lead's `cockpit_lead_decision` on a delegation another requester gave (an external agent or another
/// tile) never answers `done` without effect. 30.11.2026, 20:36:43 UTC: `changesRequested` on 2ff9402c (external
/// agent) was measured and quittiert, its worker ADF0DC heard nothing for 27 minutes. Where TC#64 handed the
/// report to the lead for acceptance (`leadAskedAt`), the correction goes to the worker's tile bound by its
/// external worker link (TC#125); everywhere else the refusal names the holder. The trust boundary of TC#34 stays.
extension CockpitRootView {
    /// The foreign holder of `id` when `caller` may not decide it; nil for the caller's own delegation, a receipt
    /// the project's lead alone decides (board start, or a report handed to it as text) and unknown IDs. Only the
    /// current lead of the receipt's project learns the holder; any other tile keeps the bare `notFound`.
    static func foreignHolder(
        _ id: String, caller: String, inbox: DelegationInbox, links: CockpitWorkerLinks = .shared,
        lead: (ProjectID) -> String?,
    ) -> String? {
        func other(_ session: String?) -> Bool {
            session.map { $0.caseInsensitiveCompare(caller) != .orderedSame } ?? false
        }
        guard let receipt = inbox.externalReceipt(id: id),
              let project = receipt.projectID.flatMap(UUID.init(uuidString:)),
              !other(lead(ProjectID(rawValue: project)) ?? "") else { return nil }
        if let worker = links.worker(for: id), let parent = links.links[worker]?.parent.rawValue.uuidString {
            return other(parent) ? "die Session \(parent)" : nil
        }
        guard receipt.externalAgentID != DelegationInbox.boardStartAgentID else { return nil }
        if receipt.externalAgentID.isEmpty {
            return other(receipt.requesterSessionID) ? receipt.holder : nil
        }
        return receipt.leadAskedAt != nil && receipt.requesterAccepts != true ? nil : receipt.holder
    }

    /// The foreign receipt whose worker a `changesRequested` must reach: an external agent's report the Cockpit
    /// handed to this project's lead for acceptance (`leadAskedAt`) and whose requester does not keep it. A board
    /// start and the lead's own delegations stay as they were (measured; their own return paths).
    static func foreignCorrection(
        _ input: InboxLeadDecision, inbox: DelegationInbox, links: CockpitWorkerLinks = .shared,
    ) -> ExternalDelegationReceipt? {
        guard input.outcome == .changesRequested, input.workPackageID == nil, let id = input.delegationID,
              links.worker(for: id) == nil, let receipt = inbox.externalReceipt(id: id),
              receipt.leadDecidesWithoutRequester, receipt.requesterAccepts != true,
              receipt.externalAgentID != DelegationInbox.boardStartAgentID, receipt.state == .reported
        else { return nil }
        return receipt
    }

    /// The worker's tile as its external worker link binds it to this delegation, and only while it runs.
    func foreignCorrectionWorker(_ receipt: ExternalDelegationReceipt) -> WorkspaceSession? {
        guard let id = receipt.sessionID.flatMap(UUID.init(uuidString:)),
              let session = workspaceSessions.first(where: { $0.id.rawValue == id }),
              CockpitWorkerLinks.shared.externalLink(of: session.id, delegation: receipt.id) != nil,
              runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true else { return nil }
        return session
    }

    static func correctionWorkerMissing(_ receipt: ExternalDelegationReceipt) -> String {
        let tile = receipt.sessionID ?? "unbekannt"
        return "Korrektur nicht zustellbar: Die Worker-Kachel \(tile) der Delegation \(receipt.id) ist nicht offen "
            + "oder nicht an sie gebunden. Nichts verbucht. Erst die Kachel wieder öffnen, dann erneut entscheiden; "
            + "sonst eine Notiz an den Auftraggeber (\(receipt.holder))."
    }

    /// Cockpit-sent text through the durable instruction queue; the intent follows delegation, revision and text,
    /// so an identical repeat never types twice and an amended reason is its own correction. True once queued or sent.
    /// `ownWorker` (TC#421): the lead's own text worker, whose corrected result is a second report (TC#253).
    func deliverLeadCorrection(
        _ input: InboxLeadDecision, of id: String, to worker: WorkspaceSession, ownWorker: Bool = false,
    ) async -> Bool {
        let text = Self.leadCorrectionText(input, id, ownWorker: ownWorker)
        let intent = CockpitBoardWaitingQuestions.stableUUID("lead-correction/v1|\(id)|\(input.sourceRevision)|\(text)")
        let receipt = await enqueueNativeInstruction(
            intentID: intent.uuidString, payloadIdentity: "lead-correction", text: text, into: worker, sender: .cockpit,
        )
        if receipt.phase == .waiting {
            deliverQueuedInputs(explicitTarget: worker.id)
        }
        let delivered = ![.failed, .rejected, .unknown].contains(receipt.phase)
        CockpitOrchestrationLog.logger.notice("""
        lead correction for \(id, privacy: .public) to worker: \(receipt.phase.rawValue, privacy: .public)
        """)
        return delivered
    }

    /// A foreign worker's second `cockpit_report` is not recorded on the receipt, so its corrected result goes back
    /// as a note. The lead's own text worker reports again: that report is the correction round (TC#253).
    static func leadCorrectionText(_ input: InboxLeadDecision, _ id: String, ownWorker: Bool = false) -> String {
        let back = ownWorker
            ? "Melde das Ergebnis mit Commit erneut per cockpit_report: Es zählt als Bericht der Korrekturrunde, "
            + "und dein Projekt-Lead entscheidet neu."
            : "Melde das Ergebnis mit Commit per cockpit_note an den Projekt-Lead; ein zweiter cockpit_report wird "
            + "nicht verbucht."
        return """
        [Cockpit] Korrektur deines Projekt-Leads zu Delegation \(id) (changesRequested auf \
        \(input.sourceRevision.prefix(12))).
        Grund: \(input.reason)
        Nächster Schritt: \(input.nextAction)
        Belege:
        \(input.evidence.map { "- " + $0 }.joined(separator: "\n"))
        Korrigiere nur die benannten Punkte im selben Worktree und committe. \(back)
        """
    }
}
