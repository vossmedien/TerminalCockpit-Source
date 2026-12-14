import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

public struct InboxLeadDecision: Codable, Equatable, Sendable {
    public let delegationID: String?
    public let workPackageID: UUID?
    /// The reviewed Git revision; it must be the acceptance's current one.
    public let sourceRevision: String
    public let outcome: LeadHandbackDecision.Outcome
    public let reason: String
    public let nextAction: String
    public let evidence: [String]
    /// Nil: the lead checked all of the contract's criteria.
    public let checkedCriteria: [String]?
    public let deliveryEvidence: [String: String]?
    public let deliveryNotApplicable: [String: String]?
    public let boardIssue: Int?
    public let completesTicket: Bool?

    public init(
        delegationID: String?, workPackageID: UUID?, sourceRevision: String, outcome: LeadHandbackDecision.Outcome,
        reason: String, nextAction: String, evidence: [String], checkedCriteria: [String]? = nil,
        deliveryEvidence: [String: String]? = nil, deliveryNotApplicable: [String: String]? = nil,
        boardIssue: Int? = nil, completesTicket: Bool? = nil,
    ) throws {
        let texts = [reason, nextAction] + evidence
        guard delegationID.map(ExternalDelegationReceipt.isValidID) ?? (workPackageID != nil || boardIssue != nil),
              sourceRevision.count == 40, sourceRevision.allSatisfy({ $0.isHexDigit && !$0.isUppercase }),
              !evidence.isEmpty, evidence.count <= 8, boardIssue.map({ $0 > 0 }) ?? true,
              texts.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf8.count <= 2000 })
        else { throw InboxDecisionDeskError.invalid }
        self.delegationID = delegationID
        self.workPackageID = workPackageID
        self.sourceRevision = sourceRevision
        self.outcome = outcome
        self.reason = reason
        self.nextAction = nextAction
        self.evidence = evidence
        self.checkedCriteria = checkedCriteria
        self.deliveryEvidence = deliveryEvidence
        self.deliveryNotApplicable = deliveryNotApplicable
        self.boardIssue = boardIssue
        self.completesTicket = completesTicket
    }

    /// The inbox entry it settles; a delegation-only call addresses the acceptance itself, a ticket-only verdict
    /// its board ticket.
    public var eventID: String {
        if let workPackageID {
            return "work-package|" + workPackageID.uuidString
        }
        return delegationID.map { "lead-handback|" + $0 } ?? "board-ticket|\(boardIssue ?? 0)"
    }

    public var isTicketVerdict: Bool {
        delegationID == nil && workPackageID == nil && boardIssue != nil
    }
}

public enum LeadDecisionRefusal: LocalizedError, Equatable {
    case notFound, ambiguous, foreignLead, revision(current: String), blocked(String), decided(String)
    case notIntegrated(String)
    case foreign(holder: String)

    public var errorDescription: String? {
        switch self {
        case .notFound: "Keine offene Lead-Abnahme zu dieser Delegation/diesem Arbeitspaket."
        case let .foreign(holder):
            "Keine Abnahme dieses Leads: Die Delegation hat \(holder) erteilt, dort liegt die Abnahme. Nichts "
                + "verbucht, nichts zugestellt. Weg: eine Notiz an den Auftraggeber."
        case .ambiguous: "Mehrere offene Abnahmen zu dieser Delegation; work_package angeben."
        case .foreignLead: "Nur der zuständige Projektlead (dieselbe Kachel und Bindung) darf entscheiden."
        case let .revision(current): "Revision passt nicht; aktuelle Abnahmerevision ist \(current)."
        case let .blocked(reason): reason
        case let .decided(outcome): "Für diese Revision ist bereits \(outcome) hinterlegt."
        case let .notIntegrated(why):
            "Für diese Revision ist bereits changesRequested hinterlegt. accepted danach nur, wenn die Revision "
                + "belegt im Ziel-Branch liegt (Vorfahre, vom Cockpit per Git geprüft): \(why)"
        }
    }
}

public extension ExternalDelegationReceipt {
    var holder: String {
        if !externalAgentID.isEmpty {
            return "der externe Agent „\(externalAgentID)“"
        }
        return requesterSessionID.map { "die Session \($0)" } ?? "ein anderer Auftraggeber"
    }
}

public extension LeadHandbackReceipt {
    func leadDecision(
        _ input: InboxLeadDecision, caller: SessionID, currentLead: ProjectLeadBinding?,
        integration: IntegratedRevision.Check? = nil,
    ) throws -> LeadHandbackDecision? {
        guard let currentLead, caller == currentLead.sessionID, lead.identity.sessionID == caller,
              currentLead.projectID == lead.identity.projectID, currentLead.accountID == lead.identity.accountID,
              currentLead.threadID == lead.identity.threadID
        else { throw LeadDecisionRefusal.foreignLead }
        guard input.sourceRevision == sourceRevision
        else { throw LeadDecisionRefusal.revision(current: sourceRevision) }
        if let existing = decision {
            // A delivery review adds new delivery proof to the same `accepted`; anything else repeats it.
            let delivers = existing.outcome == .accepted && deliverySubmission != nil
                && (input.deliveryEvidence ?? [:]).contains { existing.deliveryEvidence?[$0.key] != $0.value }
            guard existing.outcome != input.outcome || delivers else { return nil }
            let reopens = existing.outcome == .changesRequested && input.outcome == .accepted
            if reopens, integration?.proof == nil {
                throw LeadDecisionRefusal.notIntegrated(integration?.refusal ?? "nicht geprüft")
            }
            guard existing.outcome == .externalDeliveryGate || delivers || reopens else {
                throw LeadDecisionRefusal.decided(existing.outcome.rawValue)
            }
        }
        let made = LeadHandbackDecision(
            outcome: input.outcome, reportDigest: reportDigest, sourceRevision: sourceRevision,
            checkedCriteria: input.checkedCriteria ?? contract.acceptanceCriteria, evidence: input.evidence,
            owner: caller.rawValue.uuidString, nextAction: input.nextAction, reason: input.reason,
            deliveryEvidence: input.deliveryEvidence, deliveryNotApplicable: input.deliveryNotApplicable,
            integratedInto: input.outcome == .accepted ? integration?.proof : nil,
        )
        // The merge-conflict gate of 1614 stays the one hard block for `accepted`.
        if let block = IntegrationPrecheck.acceptanceBlock(made, for: self) {
            throw LeadDecisionRefusal.blocked(block)
        }
        return made
    }
}
