import CockpitInboxFeature
import CodexAPI
import CoreDomain
import Foundation
import ProjectFeature

extension CockpitRootView {
    /// Only new intents prepare the confirmed original system park. Existing nonces retain their guards.
    /// Requires the accepted 83/56b AutoPark source package; never borrows central action permission.
    func prepareLeadHandbackOriginalRestore(
        _ receipt: LeadHandbackReceipt, target: WorkspaceSession, intentID: String,
    ) async throws {
        guard runtimeStore.runtime(for: target.id)?.lifecycle.isRunning != true,
              let proof = CockpitScopeStopLatch.shared.autoPark(for: target.id) else { return }
        let worker = try await requireLeadHandbackAuthority(receipt).worker
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        guard proof.phase == .parked, proof.owner == nil,
              try await NativeInstructionJournal.shared.lookup(intentID) == nil else {
            throw LeadHandbackError.nativeBoundary(
                "Originalrestore benötigt eine neue, bestätigte Parkgeneration ohne vorhandenen HB3-Intent. "
                    + "Owner Projektlead: vorhandene Quittung prüfen; kein Replay.",
            )
        }
        let owner = CockpitAutoParkProof.Owner(
            requestID: intentID,
            payloadDigest: Self.leadHandbackRestoreDigest(receipt, target: target, intent: intentID),
        )
        try await performAutoParkRestore(proof, owner: owner, target: target, authorize: { current in
            try await requireLeadHandbackAuthority(receipt)
            let goal = try await readAutoParkGoal(target)
            guard Self.leadHandbackRestoreGoalMatches(receipt, target: target, proof: current, fresh: goal) else {
                throw LeadHandbackError.nativeBoundary(
                    "Originalrestore: ursprüngliches Goal nicht aktuell bestätigt oder nativ gestoppt. "
                        + "Owner Projektlead: konkrete Goalgrenze klären; keine Reaktivierung.",
                )
            }
            try await requireLeadHandbackAuthority(receipt)
        }, check: { current in
            try requireLeadHandbackRestoreContext(
                current,
                original: proof,
                owner: owner,
                receipt: receipt,
                target: target,
                worker: worker,
                permit: permit,
            )
        })
        try await requireLeadHandbackAuthority(receipt)
        try requireLeadHandbackRestoredProcess(receipt, target: target, intent: intentID)
    }

    private func requireLeadHandbackRestoreContext(
        _ current: CockpitAutoParkProof, original: CockpitAutoParkProof, owner: CockpitAutoParkProof.Owner,
        receipt: LeadHandbackReceipt, target: WorkspaceSession, worker: WorkspaceSession,
        permit: CockpitGlobalStopPermit,
    ) throws {
        try Task.checkCancellation()
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        try requireAutoParkTarget(current, target: target)
        let binding = target.id == receipt.origin.identity.sessionID ? receipt.origin : receipt.lead
        // `worker` was resolved through the immutable launch/history proof before restore; authorize
        // rechecks that proof across awaits. This snapshot must still match the exact restore target.
        let accountMatches = target.id == worker.id
            ? SessionGoalBinding(worker).matches(target)
            && worker.effectiveHistoryAccountID == target.effectiveHistoryAccountID
            : binding.identity.accountID == target.accountID
        guard current.generation == original.generation, current.matches(target),
              current.owner == nil || current.owner == owner,
              binding.identity.sessionID == target.id, accountMatches,
              binding.identity.projectID == target.projectID, binding.identity.threadID == target.threadID,
              binding.workingDirectory == target.path,
              CockpitAccountWorkReserve.shared.blocked[target.accountID] == nil else {
            throw LeadHandbackError.conflict
        }
        try CockpitAccountWorkReserve.shared.requireWork(target.accountID)
    }

    /// The initiating handback must still own the confirmed PID/birth when native delivery occurs.
    func requireLeadHandbackRestoredProcess(
        _ receipt: LeadHandbackReceipt, target: WorkspaceSession, intent: String,
    ) throws {
        guard let proof = CockpitScopeStopLatch.shared.autoPark(for: target.id),
              proof.owner?.requestID == intent else { return }
        guard proof.phase == .restored, proof.matches(target), let process = proof.process,
              proof.owner?.payloadDigest == Self.leadHandbackRestoreDigest(receipt, target: target, intent: intent)
        else { throw LeadHandbackError.conflict }
        let running = try runningSessionReopen(target)
        guard running.0 == process.pid, running.1 == process.birth else { throw LeadHandbackError.conflict }
    }

    static func leadHandbackRestoreGoalMatches(
        _ receipt: LeadHandbackReceipt, target: WorkspaceSession,
        proof: CockpitAutoParkProof, fresh: CodexThreadGoalSnapshot?,
    ) -> Bool {
        guard proof.matches(target) else { return false }
        if target.id == receipt.origin.identity.sessionID {
            return proof.goal?.matches(fresh) == true && fresh?.createdAt == receipt.origin.goalCreatedAt
                && fresh?.objective == receipt.origin.objective && fresh?.tokenBudget == receipt.origin.goalTokenBudget
        }
        guard target.id == receipt.lead.identity.sessionID else { return false }
        // Preserve 83's Goal fence. A permanent lead may have no Goal, but no completed Goal is resumed here.
        return proof.goal.map { $0.matches(fresh) } ?? (fresh == nil)
    }

    private static func leadHandbackRestoreDigest(
        _ receipt: LeadHandbackReceipt, target: WorkspaceSession, intent: String,
    ) -> String {
        nativeInstructionPayloadDigest(
            payloadIdentity: "lead-handback-original-restore/v1",
            text: [
                receipt.reportDigest,
                receipt.sourceRevision,
                intent,
                target.id.rawValue.uuidString,
                target.accountID.rawValue.uuidString,
                target.effectiveHistoryAccountID.rawValue.uuidString,
                target.threadID ?? "",
                target.path,
                String(receipt.origin.goalCreatedAt ?? 0),
            ]
            .joined(separator: "\n"),
        )
    }
}
