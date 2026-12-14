import CockpitInboxFeature
import CodexAPI
import CoreDomain
import Foundation
import ProjectFeature

/// Resolves a runtime account change without rewriting the report's original provenance.
enum CockpitLeadHandbackWorker {
    @MainActor static func matches(
        _ origin: LeadHandbackBinding, current: WorkspaceSession, launch: NativeInstructionReceipt,
        showedEarlier: (AccountID, String) -> Bool,
    ) -> Bool {
        let identity = origin.identity
        guard identity.sessionID == current.id, identity.projectID == current.projectID,
              let thread = identity.threadID, thread == current.threadID,
              origin.workingDirectory == current.path else { return false }
        if identity.accountID == current.accountID {
            return true
        }
        // Reuse a05a's launch/history proof; this only bridges Codex account changes on the same thread.
        return !current.isClaudeSession && launch.target.engineIdentifier == "codex"
            && launch.target.sessionID == current.id && launch.target.projectID == current.projectID
            && launch.launchState == .bound && [.accepted, .resultSubmitted, .verified].contains(launch.phase)
            && CockpitSessionNoteAuthority.launchMatches(current, receipt: launch)
            && showedEarlier(identity.accountID, thread)
    }

    static func deliveryBelongsToLead(_ receipt: LeadHandbackReceipt, goal: CodexThreadGoalSnapshot?) -> Bool {
        guard let decision = receipt.decision, decision.outcome == .accepted,
              decision.owner == receipt.lead.identity.sessionID.rawValue.uuidString,
              receipt.deliverySubmission == nil, let createdAt = receipt.origin.goalCreatedAt,
              let goal, goal.state == .complete, goal.createdAt == createdAt,
              goal.objective == receipt.origin.objective, goal.tokenBudget == receipt.origin.goalTokenBudget
        else { return false }
        do { try decision.validateContent(for: receipt) } catch { return false }
        return !receipt.deliveryComplete
    }
}

extension CockpitRootView {
    func requireLeadHandbackWorkerSource(
        _ receipt: LeadHandbackReceipt, launch: NativeInstructionRecord, worker: WorkspaceSession,
    ) async throws {
        let source = try await NativeInstructionJournal.shared.lookup(receipt.sourceIntentID)
        if let source, source.receipt.authorizationScope == "worker-report" {
            // Includes original parent handoff and Move-Origin fences; the caller names the verdict. The launch is
            // the stored one the caller looked up: the projection may have evicted an old one (TC#148).
            _ = try workerReportAuthority(for: source, launch: launch.receipt, logging: false)
        } else if receipt.sourceIntentID.hasPrefix("global-worker-report:") {
            try await requireGlobalLeadHandbackSource(receipt)
        } else {
            guard source == launch, let external = DelegationInbox.standard.externalReceipt(id: receipt.delegationID),
                  external.state == .reported, external.sessionID == worker.id.rawValue.uuidString,
                  external.accountID.flatMap(UUID.init(uuidString:)).map({
                      $0 == worker.accountID.rawValue || Self.tileShowed(
                          worker.id,
                          accountID: .init(rawValue: $0),
                          threadID: worker.threadID ?? "",
                      )
                  }) == true,
                  external.threadID == worker.threadID, external.report?.outcome == receipt.reportedOutcome.rawValue
            else { throw LeadHandbackError.conflict }
        }
    }

    /// Source acceptance and the original worker's completed Goal do not prove the lead's delivery.
    /// Keep that obligation visible; the normal one-shot decision still needs its own durable acknowledgement.
    func noteCompletedSourceDeliveryOwner(_ receipt: LeadHandbackReceipt) async throws -> LeadHandbackReceipt {
        let authority = try await requireLeadHandbackAuthority(receipt)
        let inbox = DelegationInbox.standard
        guard try inbox.leadHandback(digest: receipt.reportDigest) == receipt else {
            throw LeadHandbackError.conflict
        }
        guard CockpitLeadHandbackWorker.deliveryBelongsToLead(receipt, goal: authority.goal.native)
        else { return receipt }
        if let failure = receipt.attention,
           CockpitLeadHandbackObservation.surfacedFailures[receipt.reportDigest] == failure {
            // A failure later in this same consumption is still current; keep it instead of ping-ponging.
            await projectLeadHandbackDecision(receipt)
            return receipt
        }
        try inbox.recordLeadHandbackFollowup(
            digest: receipt.reportDigest, origin: receipt.origin,
            attention: "Quellenpaket abgenommen; originales Worker-Goal abgeschlossen. Lead "
                + receipt.lead.identity.sessionID.rawValue.uuidString
                + ": verbleibende Integration/Lieferung gemäß Abnahme weiterführen und belegen. "
                + "Lieferung und Cleanup sind damit nicht bestätigt.",
        )
        guard let current = try inbox.leadHandback(digest: receipt.reportDigest) else {
            throw LeadHandbackError.conflict
        }
        await projectLeadHandbackDecision(current)
        return current
    }
}
