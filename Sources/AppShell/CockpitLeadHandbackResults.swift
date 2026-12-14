import CockpitInboxFeature
import CodexAPI
import CoreDomain
import Foundation
import ProjectFeature

struct LeadHandbackWorkerUpdate: Decodable {
    let kind: String
    let reportDigest: String
    let sourceRevision: String
    let evidence: [String]

    func isCorrection(for receipt: LeadHandbackReceipt) -> Bool {
        kind == "correction" || (kind == "delivery" && sourceRevision != receipt.sourceRevision
            && receipt.decision?.outcome == .changesRequested)
    }
}

enum LeadHandbackEnvelope {
    static func decodeDecision(_ text: String, for receipt: LeadHandbackReceipt) throws -> LeadHandbackDecision {
        let decision = try decode(
            text, role: "lead", as: LeadHandbackDecision.self,
            matching: { $0.reportDigest == receipt.reportDigest && $0.sourceRevision == receipt.sourceRevision },
        )
        // Valid JSON can still violate the decision contract, e.g. contain more than eight evidence entries.
        // Reject it inside the caller's existing one-shot format repair, before any decision is recorded.
        try decision.validateContent(for: receipt)
        return decision
    }

    static func decode<Value: Decodable>(
        _ text: String, role: String, as _: Value.Type, matching: (Value) -> Bool,
    ) throws -> Value {
        let start = "[cockpit-\(role)-handback:v1]", end = "[/cockpit-\(role)-handback]"
        guard text.utf8.count <= 131_072 else { throw LeadHandbackError.invalid }
        var cursor = text.startIndex, matches: [Value] = []
        while let first = text.range(of: start, range: cursor ..< text.endIndex) {
            guard let last = text.range(of: end, range: first.upperBound ..< text.endIndex)
            else { throw LeadHandbackError.invalid }
            let value = try JSONDecoder().decode(
                Value.self,
                from: Data(text[first.upperBound ..< last.lowerBound].utf8),
            )
            if matching(value) {
                matches.append(value)
            }
            cursor = last.upperBound
        }
        guard matches.count == 1, let value = matches.first else { throw LeadHandbackError.invalid }
        return value
    }
}

extension CockpitRootView {
    func consumeLeadHandback(_ observed: LeadHandbackReceipt) async throws {
        let inbox = DelegationInbox.standard
        // Cleanup remains a lead-owned follow-up.
        guard observed.milestones[.sessionClosed] == nil, await !settledWithoutWorker(observed) else { return }
        try await requireLeadHandbackAuthority(observed)
        if observed.decision == nil || observed.deliverySubmission != nil {
            try await queueLeadHandbackReview(observed, delivery: observed.deliverySubmission != nil)
            try await consumeLeadHandbackReview(observed)
        }
        if observed.decision?.outcome == .externalDeliveryGate {
            try await consumeLaterLeadHandbackDecision(observed)
        }
        guard let receipt = try inbox.leadHandback(digest: observed.reportDigest),
              receipt.decision != nil else { return }
        let current = try await noteCompletedSourceDeliveryOwner(receipt)
        try await consumeLeadHandbackDecision(current)
    }

    private func consumeLeadHandbackDecision(_ receipt: LeadHandbackReceipt) async throws {
        let inbox = DelegationInbox.standard
        try await queueLeadHandbackDecision(receipt)
        let intent = Self.leadHandbackDecisionIntent(receipt)
        guard let record = try await acceptedLeadHandbackRecord(intent) else { return }
        if receipt.milestones[.decisionTurnAccepted] == nil {
            _ = try inbox.recordLeadHandbackMilestone(
                digest: receipt.reportDigest,
                origin: receipt.origin,
                milestone: .decisionTurnAccepted,
                evidence: "native:\(intent)/\(record.receipt.nativeTurnID ?? "")",
            )
        }
        guard let result = try await leadHandbackNativeResult(record), result.status == .completed else { return }
        if receipt.deliveryComplete {
            try await closeDeliveredLeadHandback(receipt, intent: intent)
            return
        }
        if let followup = try await laterLeadHandbackResult(
            after: record,
            report: receipt.reportDigest,
            role: "worker",
        ) {
            try await consumeLeadHandbackWorkerResult(followup, receipt: receipt)
        } else if receipt.decision?.outcome != .externalDeliveryGate {
            try await consumeLeadHandbackWorkerResult(result, receipt: receipt)
        }
    }

    /// The original worker tile is gone: nothing can be forwarded, so a recorded decision settles its
    /// package instead of failing the full authority as `conflict` on every pass (#26).
    private func settledWithoutWorker(_ receipt: LeadHandbackReceipt) async -> Bool {
        guard receipt.decision != nil,
              !isWorkspaceSession(receipt.origin.identity.sessionID) else { return false }
        await projectLeadHandbackDecision(receipt)
        return true
    }

    private func closeDeliveredLeadHandback(_ receipt: LeadHandbackReceipt, intent: String) async throws {
        // Reuse all quiet/draft/STOP/native-Goal guards; never close the permanent lead.
        guard let delivered = try await projectDeliveredLeadHandbackCompletion(receipt) else { return }
        announceCompletion(delivered.worker, marker: delivered.marker, objective: delivered.objective)
        await closeFinishedWorkerTiles()
        await closeCompletedSessionTiles()
        if !isWorkspaceSession(receipt.origin.identity.sessionID) {
            _ = try DelegationInbox.standard.recordLeadHandbackMilestone(
                digest: receipt.reportDigest, origin: receipt.origin, milestone: .sessionClosed,
                evidence: "native:\(intent):original-session-closed-history-retained",
            )
        }
    }

    private func consumeLaterLeadHandbackDecision(_ receipt: LeadHandbackReceipt) async throws {
        let intent = Self.leadHandbackIntent("review", receipt)
        guard let original = try await NativeInstructionJournal.shared.lookup(intent),
              let result = try await laterLeadHandbackResult(
                  after: original,
                  report: receipt.reportDigest,
                  role: "lead",
              )
        else { return }
        let decision = try LeadHandbackEnvelope.decodeDecision(
            Self.leadHandbackFinalText(result), for: receipt,
        )
        try await requireLeadHandbackAuthority(receipt)
        if let block = await Self.nativeAcceptanceRefusal(decision, receipt: receipt, conflict: false) { // TC#344
            throw LeadHandbackError.nativeBoundary(block)
        }
        try await applyLeadHandbackDecision(decision, receipt: receipt)
    }

    private func consumeLeadHandbackReview(_ receipt: LeadHandbackReceipt) async throws {
        let delivery = receipt.deliverySubmission != nil
        let phase = delivery ? "delivery" : "review"
        let base = Self.leadHandbackIntent(phase, receipt)
        let repair = Self.leadHandbackIntent(phase + "-decision-required", receipt)
        let repaired = try await NativeInstructionJournal.shared.lookup(repair)
        let intent = repaired == nil ? base : repair
        guard let record = try await acceptedLeadHandbackRecord(intent) else { return }
        let inbox = DelegationInbox.standard
        if receipt.milestones[.leadTurnAccepted] == nil {
            _ = try inbox.recordLeadHandbackMilestone(
                digest: receipt.reportDigest,
                origin: receipt.origin,
                milestone: .leadTurnAccepted,
                evidence: "native:\(intent)/\(record.receipt.nativeTurnID ?? "")",
            )
        }
        guard let result = try await leadHandbackNativeResult(record), result.status == .completed else { return }
        let decision: LeadHandbackDecision
        do {
            decision = try LeadHandbackEnvelope.decodeDecision(
                Self.leadHandbackFinalText(result), for: receipt,
            )
        } catch {
            if repaired == nil {
                try await queueLeadHandbackReview(receipt, delivery: delivery, repair: true)
            }
            throw LeadHandbackError.invalid // Owner-visible decision task; at most one concrete format correction.
        }
        try await refuseConflictingAcceptance(decision, receipt: receipt, delivery: delivery, repaired: repaired != nil)
        try await requireLeadHandbackAuthority(receipt)
        guard try await NativeInstructionJournal.shared.lookup(intent)?.receipt == record.receipt else {
            throw LeadHandbackError.conflict
        }
        try await applyLeadHandbackDecision(decision, receipt: receipt)
    }

    /// A proven conflict, rechecked against a moved target, or a failing live read (TC#344) refuses `accepted`.
    /// The lead gets one concrete rejection; a repeated accepted stays an owner task.
    private func refuseConflictingAcceptance(
        _ decision: LeadHandbackDecision, receipt: LeadHandbackReceipt, delivery: Bool, repaired: Bool,
    ) async throws {
        guard let block = await Self.nativeAcceptanceRefusal(decision, receipt: receipt, conflict: true) else { return }
        if !repaired {
            try await queueLeadHandbackReview(receipt, delivery: delivery, repair: true, rejection: block)
        }
        throw LeadHandbackError.nativeBoundary(block)
    }

    func applyLeadHandbackDecision(
        _ decision: LeadHandbackDecision, receipt: LeadHandbackReceipt,
    ) async throws {
        let inbox = DelegationInbox.standard
        let updated = try inbox.recordLeadHandbackDecision(decision, lead: receipt.lead)
        for (key, proof) in decision.deliveryEvidence ?? [:] {
            guard let milestone = LeadHandbackReceipt.Milestone(rawValue: key), updated.milestones[milestone] == nil
            else { continue }
            _ = try inbox.recordLeadHandbackMilestone(
                digest: receipt.reportDigest,
                origin: receipt.origin,
                milestone: milestone,
                evidence: proof,
            )
        }
        await projectLeadHandbackDecision(updated)
    }

    func projectLeadHandbackDecision(_ receipt: LeadHandbackReceipt) async {
        guard let decision = receipt.decision, let controller = orchestration,
              let package = controller.state.workPackages.first(where: {
                  $0.sourceReferences.contains("worker-report-sha256:" + receipt.reportDigest)
              }) else { return }
        let reason = "\(decision.outcome.rawValue): Owner \(decision.owner); \(decision.reason) "
            + "Nächste Aktion: \(decision.nextAction)"
        guard package.statusReason != reason else { return }
        _ = await controller.recordLeadHandbackTaskDecision(
            packageID: package.id,
            expectedRevision: package.revision,
            reportDigest: receipt.reportDigest,
            sourceRevision: receipt.sourceRevision,
            lead: package.owner,
            accepted: decision.outcome == .accepted,
            reason: reason,
            evidence: ["worker-report-sha256:" + receipt.reportDigest],
        )
    }

    private func consumeLeadHandbackWorkerResult(
        _ result: CodexNativeTurnResult, receipt: LeadHandbackReceipt,
    ) async throws {
        let update = try LeadHandbackEnvelope.decode(
            Self.leadHandbackFinalText(result), role: "worker", as: LeadHandbackWorkerUpdate.self,
            matching: { $0.reportDigest == receipt.reportDigest },
        )
        try await requireLeadHandbackAuthority(receipt)
        let inbox = DelegationInbox.standard
        switch update.kind {
        case _ where update.isCorrection(for: receipt):
            let checkout = try await GitWorkspaceService(executor: CockpitGitWorkspace.executor)
                .inspect(URL(fileURLWithPath: receipt.origin.workingDirectory))
            guard checkout.head == update.sourceRevision else { throw LeadHandbackError.conflict }
            let factCheck = await Self.reportFactCheck(
                update.evidence, ownedFiles: receipt.contract.ownedFiles,
                worktree: receipt.origin.workingDirectory, delegationID: receipt.delegationID,
            )
            let precheck = await Self.reportPrecheck(
                update.evidence, ownedFiles: receipt.contract.ownedFiles,
                provides: receipt.contract.provides ?? [], worktree: receipt.origin.workingDirectory,
                revision: update.sourceRevision,
            )
            let corrected = try inbox.recordLeadHandbackCorrection(
                digest: receipt.reportDigest,
                origin: receipt.origin,
                expectedRevision: receipt.sourceRevision,
                sourceRevision: update.sourceRevision,
                evidence: update.evidence,
                factCheck: factCheck,
                precheck: precheck,
            )
            try await queueLeadHandbackReview(corrected)
        case "delivery":
            guard update.sourceRevision == receipt.sourceRevision else { throw LeadHandbackError.conflict }
            try inbox.recordLeadHandbackFollowup(
                digest: receipt.reportDigest,
                origin: receipt.origin,
                deliveryEvidence: update.evidence,
            )
        default: throw LeadHandbackError.invalid
        }
    }

    func leadHandbackNativeResult(_ record: NativeInstructionRecord) async throws -> CodexNativeTurnResult? {
        guard let thread = record.receipt.observedThreadID ?? record.receipt.target.threadID,
              let turn = record.receipt.nativeTurnID,
              let target = workspaceSessions.first(where: { $0.id == record.receipt.target.sessionID }),
              Self.matchesNativeSession(record.receipt, actual: target), !target.isClaudeSession,
              let sessionCommands else { return nil }
        let result = try await sessionCommands.nativeTurnResult(
            accountID: target.accountID, threadID: thread, turnID: turn,
        )
        guard try await NativeInstructionJournal.shared.lookup(record.receipt.intentID)?.receipt == record.receipt,
              result?.threadID == thread, result?.turnID == turn else { throw LeadHandbackError.conflict }
        return result
    }

    private static func leadHandbackFinalText(_ result: CodexNativeTurnResult) throws -> String {
        guard result.lookup == .found, result.status == .completed, result.answerCoverage == .explicitFinal,
              !result.answerClipped, let text = result.answer else { throw LeadHandbackError.invalid }
        return text
    }

    static func leadHandbackDecisionIntent(_ receipt: LeadHandbackReceipt) -> String {
        "lead-handback:decision:\(receipt.reportDigest):\(receipt.decisions.count):\(receipt.sourceRevision)"
    }
}
