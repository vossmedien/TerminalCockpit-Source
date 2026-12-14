import CoreDomain
import Darwin
import Foundation
import PersistenceAPI
import ProjectFeature

/// A session's delegation keeps a receipt like an external one, without an agent ID: a lost or
/// misdelivered Cockpit notice (d329c5f9, 06.10.: declined into another account session) then no
/// longer leaves its requester and the coordinator with "unknown, not proven" for days.
public extension DelegationInbox {
    func leadHandback(for report: DelegationReport) throws -> LeadHandbackReceipt? {
        try leadHandback(digest: LeadHandbackReceipt.identity(of: report))
    }

    /// A legacy request may have no receipt; invalid IDs and unreadable existing files are not legacy.
    func isExternalReceiptMissing(id: String) -> Bool {
        guard ExternalDelegationReceipt.isValidID(id) else { return false }
        return !FileManager.default
            .fileExists(atPath: directory.appending(path: ExternalDelegationReceipt.fileName(id)).path)
    }

    /// A session receipt only; an external agent's receipt stays bound to that agent.
    func sessionReceipt(id: String) -> ExternalDelegationReceipt? {
        externalReceipt(id: id).flatMap { $0.externalAgentID.isEmpty ? $0 : nil }
    }

    /// An external agent's receipt only; a session's managed delegation keeps its parent-report path.
    func agentReceipt(id: String) -> ExternalDelegationReceipt? {
        externalReceipt(id: id).flatMap { $0.externalAgentID.isEmpty ? nil : $0 }
    }

    /// Notes a managed worker's report on its session receipt; delivery to the parent stays separate.
    @discardableResult
    func recordSessionReport(_ report: DelegationReport, now: Date = Date()) -> Bool {
        guard var receipt = sessionReceipt(id: report.delegationID), receipt.record(report, now: now) else {
            return false
        }
        return (try? save(receipt)) != nil
    }

    /// Notes a reported worker's own commit on its receipt (session or external); nothing else changes.
    /// Only a full lowercase 40-hex object ID; an unchanged one writes nothing.
    @discardableResult
    func noteWorkerCommit(id: String, commit: String, now: Date = Date()) -> Bool {
        guard commit.utf8.count == 40,
              commit.utf8.allSatisfy({ (48 ... 57).contains($0) || (97 ... 102).contains($0) }),
              var receipt = externalReceipt(id: id), receipt.state == .reported, receipt.workerCommit != commit
        else { return false }
        receipt.workerCommit = commit
        receipt.updatedAt = now
        return (try? save(receipt)) != nil
    }

    /// Records what became of a session's delegation. Nothing happens without a receipt (requests
    /// from older helpers) or once the worker reported: its result is the final state.
    @discardableResult
    func settleSessionReceipt(
        id: String, state: ExternalDelegationReceipt.State, reason: String? = nil, workerSessionID: String? = nil,
        now: Date = Date(),
    ) -> Bool {
        // #348: read and written under the lock `withdraw` takes; a withdrawn receipt stays withdrawn.
        underWithdrawLock {
            guard var receipt = sessionReceipt(id: id), receipt.state != .reported, receipt.withdrawnAt == nil
            else { return false }
            receipt.state = state
            receipt.reason = reason.map(ExternalDelegationReceipt.redactedSummary)
            receipt.waitingFor = nil
            receipt.sessionID = workerSessionID ?? receipt.sessionID
            receipt.updatedAt = now
            return (try? save(receipt)) != nil
        }
    }

    /// Notes the model a session's delegation requests and how its task class was chosen (ADR 0040),
    /// so Jev's class and the applied model can be measured; a reported receipt stays as it is.
    @discardableResult
    func noteSessionRouting(
        id: String, model: String, reasoning: String, jev: ExternalDelegationReceipt.JevRecommendation,
        provider: String? = nil, now: Date = Date(),
    ) -> Bool {
        // Without a task class (explicit model or default) the effort decides the class the line counts.
        let taskClass = jev.taskClass.flatMap(DelegationTaskClass.init(rawValue:))
            ?? DelegationEscalation.inferredClass(reasoning: reasoning)
        noteLineClass(id: id, taskClass: taskClass, now: now)
        guard var receipt = sessionReceipt(id: id), receipt.state != .reported else { return false }
        if let provider {
            receipt.provider = provider
        }
        receipt.model = model
        receipt.reasoning = reasoning
        receipt.jevRecommendation = jev
        receipt.updatedAt = now
        return (try? save(receipt)) != nil
    }

    /// Read-side observation only. The authoritative mutation paths always reread their receipt.
    func cachedExternalReceipt(id: String) -> ExternalDelegationReceipt? {
        guard ExternalDelegationReceipt.isValidID(id) else { return nil }
        return try? InboxReceiptCache.shared.value(
            at: directory.appending(path: ExternalDelegationReceipt.fileName(id)),
        ) { _ in externalReceipt(id: id) }
    }

    /// The newest receipts, for the coordinator's bounded observation.
    func recentReceipts(limit: Int) -> [ExternalDelegationReceipt] {
        let names = (try? InboxListingCache.shared.names(in: directory)) ?? []
        let ids = names.filter { $0.hasPrefix("delegation-") && $0.hasSuffix(".json") }
            .map { String($0.dropFirst("delegation-".count).dropLast(".json".count)) }
        let receipts = ids.compactMap { cachedExternalReceipt(id: $0) }
        // Sorts positions, not the large receipts: their copies were most of this listing (2111, #356).
        let dates = receipts.map(\.updatedAt)
        return dates.indices.sorted { dates[$0] > dates[$1] }.prefix(limit).map { receipts[$0] }
    }
}

public extension DelegationInbox {
    /// The composition root renews its existing parent/worker authority before calling this.
    /// Persist before acknowledging the original report or queuing the existing native intent.
    func captureLeadHandback(
        _ pending: PendingDelegationReport, origin: LeadHandbackBinding, lead: LeadHandbackBinding,
        sourceRevision: String, contract: DelegationContract, evidence: [String], sourceIntentID: String = "",
        factCheck: [String]? = nil, precheck: IntegrationPrecheck? = nil,
    ) throws -> LeadHandbackReceipt {
        try withHandbackLock {
            try requireUnchangedReport(pending)
            guard ExternalDelegationReceipt.isValidID(pending.report.delegationID),
                  origin.identity.projectID == lead.identity.projectID,
                  origin.identity.sessionID != lead.identity.sessionID, origin.goalCreatedAt != nil,
                  sourceRevision.count == 40, sourceRevision.allSatisfy({ $0.isHexDigit && !$0.isUppercase }),
                  contract.missingFields.isEmpty, !evidence.isEmpty, evidence.count <= 8,
                  contract.acceptanceCriteria.count <= 12, contract.ownedFiles.count <= 24,
                  (evidence + contract.acceptanceCriteria + contract.ownedFiles).allSatisfy({
                      !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf8.count <= 2000
                  }) else { throw LeadHandbackError.invalid }
            let digest = try LeadHandbackReceipt.identity(of: pending.report)
            if let existing = try leadHandback(digest: digest) {
                guard existing.origin == origin, existing.lead == lead, existing.contract == contract,
                      existing.reportedRevision == sourceRevision,
                      existing.delegationID == pending.report.delegationID
                else { throw LeadHandbackError.conflict }
                return existing
            }
            var receipt = LeadHandbackReceipt(
                reportFile: pending.id, reportDigest: digest,
                reportFileDigest: LeadHandbackReceipt.digest(pending.data),
                sourceIntentID: sourceIntentID,
                delegationID: pending.report.delegationID,
                reportedOutcome: pending.report.outcome ?? .success,
                origin: origin, lead: lead, reportedRevision: sourceRevision, sourceRevision: sourceRevision,
                contract: contract, evidence: evidence,
                reportedAt: Date(timeIntervalSince1970: pending.report.createdAt.timeIntervalSince1970.rounded(.down)),
            )
            receipt.noteFactCheck(factCheck, revision: sourceRevision, precheck: precheck)
            try writeHandback(receipt)
            return receipt
        }
    }

    func leadHandback(digest: String) throws -> LeadHandbackReceipt? {
        let url = try directory.appending(path: LeadHandbackReceipt.fileName(digest))
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              ((attributes[.size] as? NSNumber)?.intValue ?? Int.max) <= 131_072
        else { throw LeadHandbackError.invalid }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let receipt = try decoder.decode(LeadHandbackReceipt.self, from: Data(contentsOf: url))
        guard receipt.reportDigest == digest else { throw LeadHandbackError.conflict }
        return receipt
    }

    /// Only an already authorized native lead result may enter. Historical decisions are immutable;
    /// a correction retains this original report, session and Goal rather than reporting twice.
    func recordLeadHandbackDecision(
        _ decision: LeadHandbackDecision, lead: LeadHandbackBinding,
    ) throws -> LeadHandbackReceipt {
        try withHandbackLock {
            guard var receipt = try leadHandback(digest: decision.reportDigest), receipt.lead == lead
            else { throw LeadHandbackError.conflict }
            try decision.validate(for: receipt)
            // TC#400: a correction whose revision is proven integrated may still be accepted.
            if let previous = receipt.decision, !previous.reopensCorrection(decision) {
                if previous == decision {
                    return receipt
                }
                guard previous.outcome == .externalDeliveryGate || (previous.outcome == .accepted
                    && decision.outcome == .accepted && receipt.deliverySubmission != nil),
                    decision.outcome != .externalDeliveryGate,
                    (decision.evidence.contains(where: { !previous.evidence.contains($0) })
                        || (decision.deliveryEvidence ?? [:])
                        .contains { previous.deliveryEvidence?[$0.key] != $0.value })
                else { throw LeadHandbackError.conflict }
            }
            receipt.decisions.append(decision)
            receipt.attention = nil
            try writeHandback(receipt)
            noteSessionLeadDecision(receipt)
            return receipt
        }
    }

    /// Moves an open acceptance to the project's current lead binding. The composition root proves
    /// the handover first; origin, contract and decisions stay untouched and only the same project moves.
    func rebindLeadHandback(
        digest: String, from previous: LeadHandbackBinding, to current: LeadHandbackBinding,
    ) throws -> LeadHandbackReceipt {
        try withHandbackLock {
            guard var receipt = try leadHandback(digest: digest) else { throw LeadHandbackError.invalid }
            if receipt.lead == current {
                return receipt
            }
            guard receipt.lead == previous, previous != current,
                  current.identity.projectID == previous.identity.projectID,
                  current.identity.sessionID != receipt.origin.identity.sessionID,
                  current.goalCreatedAt == nil, current.objective == nil
            else { throw LeadHandbackError.conflict }
            receipt.previousLeads = (receipt.previousLeads ?? []) + [previous]
            receipt.lead = current
            try writeHandback(receipt)
            return receipt
        }
    }

    /// Records an exact worker submission for lead verification, never inferred delivery.
    func recordLeadHandbackFollowup(
        digest: String, origin: LeadHandbackBinding, deliveryEvidence: [String]? = nil, attention: String? = nil,
    ) throws {
        try withHandbackLock {
            guard var receipt = try leadHandback(digest: digest), receipt.origin == origin,
                  attention.map({ !$0.isEmpty && $0.utf8.count <= 2000 }) ?? true,
                  deliveryEvidence.map({ !$0.isEmpty && $0.count <= 8
                          && $0.allSatisfy { !$0.isEmpty && $0.utf8.count <= 2000 } }) ?? true
            else { throw LeadHandbackError.invalid }
            if let deliveryEvidence {
                guard [.accepted, .externalDeliveryGate].contains(receipt.decision?.outcome),
                      receipt.deliverySubmission == nil || receipt.deliverySubmission == deliveryEvidence
                else { throw LeadHandbackError.conflict }
            }
            guard receipt.attention != attention || (deliveryEvidence != nil
                && receipt.deliverySubmission != deliveryEvidence) else { return }
            receipt.attention = attention
            receipt.deliverySubmission = deliveryEvidence ?? receipt.deliverySubmission
            try writeHandback(receipt)
        }
    }

    func recordLeadHandbackCorrection(
        digest: String, origin: LeadHandbackBinding, expectedRevision: String,
        sourceRevision: String, evidence: [String], factCheck: [String]? = nil, precheck: IntegrationPrecheck? = nil,
    ) throws -> LeadHandbackReceipt {
        try withHandbackLock {
            guard var receipt = try leadHandback(digest: digest), receipt.origin == origin
            else { throw LeadHandbackError.conflict }
            if receipt.sourceRevision == sourceRevision, receipt.evidence == evidence,
               receipt.decisions.last?.sourceRevision == expectedRevision {
                return receipt
            }
            guard receipt.sourceRevision == expectedRevision, receipt.decision?.outcome == .changesRequested,
                  receipt.milestones[.decisionTurnAccepted] != nil,
                  sourceRevision != expectedRevision, sourceRevision.count == 40,
                  sourceRevision.allSatisfy({ $0.isHexDigit && !$0.isUppercase }),
                  !receipt.decisions.contains(where: { $0.sourceRevision == sourceRevision }),
                  !evidence.isEmpty, evidence.count <= 8, evidence.contains(where: { !receipt.evidence.contains($0) }),
                  evidence.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          && $0.utf8.count <= 2000 }) else { throw LeadHandbackError.conflict }
            receipt.sourceRevision = sourceRevision
            receipt.evidence = evidence
            receipt.noteFactCheck(factCheck, revision: sourceRevision, precheck: precheck)
            try writeHandback(receipt)
            return receipt
        }
    }

    /// Evidence is specific to this report and revision. No milestone is inferred from another.
    /// Existing STOP, native receipt, delivery and closure guards remain the caller's obligation.
    func recordLeadHandbackMilestone(
        digest: String, origin: LeadHandbackBinding, milestone: LeadHandbackReceipt.Milestone,
        evidence: String,
    ) throws -> LeadHandbackReceipt {
        try withHandbackLock {
            guard var receipt = try leadHandback(digest: digest), receipt.origin == origin,
                  !evidence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, evidence.utf8.count <= 2000,
                  milestone != .sessionClosed || receipt.deliveryComplete,
                  milestone != .decisionTurnAccepted || receipt.decision != nil
            else { throw LeadHandbackError.invalid }
            if let previous = receipt.milestones[milestone] {
                guard previous == evidence else { throw LeadHandbackError.conflict }
                return receipt
            }
            receipt.milestoneHistory[receipt.sourceRevision + ":" + milestone.rawValue] = evidence
            try writeHandback(receipt)
            return receipt
        }
    }
}
