import CoreDomain
import CryptoKit
import Foundation
import PersistenceAPI
import ProjectFeature

/// Immutable native recipient identity. A lead may have no current Goal; a worker must have one.
public struct LeadHandbackBinding: Codable, Equatable, Sendable {
    public let identity: OrchestrationSessionIdentity
    public let workingDirectory: String
    public let goalCreatedAt: Int64?
    public let objective: String?
    public let goalTokenBudget: Int64?

    /// Retained backend endpoints may reconnect; the original native session/Goal may not move.
    public func matches(_ current: OrchestrationSessionIdentity?) -> Bool {
        current?.sessionID == identity.sessionID && current?.accountID == identity.accountID
            && current?.projectID == identity.projectID && current?.threadID == identity.threadID
    }

    public init(
        identity: OrchestrationSessionIdentity, workingDirectory: String,
        goalCreatedAt: Int64? = nil, objective: String? = nil, goalTokenBudget: Int64? = nil,
    ) throws {
        guard identity.threadID?.isEmpty == false, workingDirectory.hasPrefix("/"),
              (goalCreatedAt == nil && objective == nil)
              || (goalCreatedAt.map { $0 > 0 } == true && objective?.isEmpty == false)
        else { throw LeadHandbackError.invalid }
        self.identity = identity
        self.workingDirectory = workingDirectory
        self.goalCreatedAt = goalCreatedAt
        self.objective = objective
        self.goalTokenBudget = goalTokenBudget
    }
}

/// Evidence ledger for the existing report/native-intent lanes, never a second execution runtime.
public struct LeadHandbackReceipt: Codable, Equatable, Sendable {
    public let reportFile: String
    public let reportDigest: String
    public let reportFileDigest: String
    public let sourceIntentID: String
    public let delegationID: String
    public let reportedOutcome: DelegationOutcome
    public let origin: LeadHandbackBinding
    public internal(set) var lead: LeadHandbackBinding
    /// Lead bindings this acceptance left after a proven lead handover, oldest first; nil before.
    public internal(set) var previousLeads: [LeadHandbackBinding]?
    public let reportedRevision: String
    public internal(set) var sourceRevision: String
    public let contract: DelegationContract
    public internal(set) var evidence: [String]
    public let reportedAt: Date
    public internal(set) var attention: String?
    public internal(set) var deliverySubmission: [String]?
    public internal(set) var decisions: [LeadHandbackDecision] = []
    /// `ReportFactCheck` lines of the last checked revisions, newest last; missing in receipts written before.
    public internal(set) var factChecks: [FactCheck]?
    /// The Cockpit's fact check of the current revision; nil when it was not checked.
    public var factCheck: [String]? {
        factChecks?.last { $0.revision == sourceRevision }?.findings
    }

    /// Keeps the handback small: corrections add revisions, only the newest few stay.
    static let factCheckRevisions = 5

    mutating func noteFactCheck(_ findings: [String]?, revision: String, precheck: IntegrationPrecheck? = nil) {
        guard findings != nil || precheck != nil else { return }
        let others = (factChecks ?? []).filter { $0.revision != revision }
        let check = FactCheck(revision: revision, findings: findings ?? [], precheck: precheck)
        factChecks = Array((others + [check]).suffix(Self.factCheckRevisions))
    }

    public var decision: LeadHandbackDecision? {
        decisions.last.flatMap { $0.sourceRevision == sourceRevision ? $0 : nil }
    }

    /// Native acceptance, source integration and delivery are distinct facts, each with its own proof.
    public internal(set) var milestoneHistory: [String: String] = [:]
    public var milestones: [Milestone: String] {
        Dictionary(uniqueKeysWithValues: Milestone.allCases.compactMap { milestone in
            milestoneHistory[sourceRevision + ":" + milestone.rawValue].map { (milestone, $0) }
        })
    }

    public enum Milestone: String, Codable, CaseIterable, Sendable {
        case leadTurnAccepted, decisionTurnAccepted, commit, main, remote, installedDelivery, cleanup, sessionClosed
    }

    public var needsAttention: Bool {
        milestones[.sessionClosed] == nil
            || (milestones[.cleanup] == nil && decision?.deliveryNotApplicable?["cleanup"] == nil)
    }

    public var nextAction: String {
        if milestones[.sessionClosed] != nil, milestones[.cleanup] == nil {
            return "Lead \(lead.identity.sessionID.rawValue): nach bestätigtem Ownerende taskeigenes Worktree/Branch "
                + "regulär bereinigen und den tatsächlichen Cleanupbeleg nachreichen."
        }
        return attention ?? decision?.nextAction
            ?? "Lead \(lead.identity.sessionID.rawValue): Report \(reportedOutcome.rawValue), "
            + "Revision \(sourceRevision) gegen Kriterien, "
            + "Dateigrenzen, Belege, Gesamtauftrag und Lieferabhängigkeiten prüfen und konkret entscheiden."
    }

    /// This is only a gate for the existing guarded closure, never permission to close a session.
    public var deliveryComplete: Bool {
        decision?.outcome == .accepted
            && [Milestone.leadTurnAccepted, .decisionTurnAccepted, .commit, .main, .remote, .installedDelivery]
            .allSatisfy { milestones[$0] != nil || decision?.deliveryNotApplicable?[$0.rawValue] != nil }
    }
}

public struct LeadHandbackDecision: Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Sendable { case accepted, changesRequested, externalDeliveryGate }
    public let outcome: Outcome
    public let reportDigest: String
    public let sourceRevision: String
    public let checkedCriteria: [String]
    public let evidence: [String]
    public let owner: String
    public let nextAction: String
    public let reason: String
    public let deliveryEvidence: [String: String]?
    public let deliveryNotApplicable: [String: String]?
    /// TC#400: the Cockpit's own Git proof that `sourceRevision` is an ancestor of the integration target
    /// ("origin/main@<commit>"); only it lets an `accepted` follow a `changesRequested` on the same revision.
    /// Nil in every other decision and in receipts written before.
    public let integratedInto: String?

    public init(
        outcome: Outcome, reportDigest: String, sourceRevision: String, checkedCriteria: [String],
        evidence: [String], owner: String, nextAction: String, reason: String,
        deliveryEvidence: [String: String]? = nil, deliveryNotApplicable: [String: String]? = nil,
        integratedInto: String? = nil,
    ) {
        self.outcome = outcome; self.reportDigest = reportDigest; self.sourceRevision = sourceRevision
        self.checkedCriteria = checkedCriteria; self.evidence = evidence; self.owner = owner
        self.nextAction = nextAction; self.reason = reason
        self.deliveryEvidence = deliveryEvidence
        self.deliveryNotApplicable = deliveryNotApplicable
        self.integratedInto = integratedInto
    }

    /// TC#400: an `accepted` after this `changesRequested` on the same revision, proven integrated.
    func reopensCorrection(_ next: LeadHandbackDecision) -> Bool {
        outcome == .changesRequested && next.outcome == .accepted && next.integratedInto != nil
            && next.sourceRevision == sourceRevision
    }

    func validate(for receipt: LeadHandbackReceipt) throws {
        try validateContent(for: receipt)
        if let block = IntegrationPrecheck
            .acceptanceBlock(self, for: receipt) {
            throw LeadHandbackError.nativeBoundary(block)
        }
    }

    /// Validate the reply before requesting a format correction; authority and refreshed merge gates still apply.
    public func validateContent(for receipt: LeadHandbackReceipt) throws {
        guard reportDigest == receipt.reportDigest, sourceRevision == receipt.sourceRevision,
              Set(checkedCriteria) == Set(receipt.contract.acceptanceCriteria),
              !evidence.isEmpty, evidence.count <= 8,
              (deliveryEvidence?.count ?? 0) + (deliveryNotApplicable?.count ?? 0) <= 5,
              Set((deliveryEvidence ?? [:]).keys).isDisjoint(with: (deliveryNotApplicable ?? [:]).keys),
              (Array((deliveryEvidence ?? [:]).keys) + Array((deliveryNotApplicable ?? [:]).keys)).allSatisfy({
                  ["commit", "main", "remote", "installedDelivery", "cleanup"].contains($0)
              }), ((deliveryEvidence?.isEmpty ?? true) && (deliveryNotApplicable?.isEmpty ?? true))
              || outcome == .accepted,
              (evidence + [owner, nextAction, reason] + Array((deliveryEvidence ?? [:]).values)
                  + Array((deliveryNotApplicable ?? [:]).values)).allSatisfy({
                  !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.utf8.count <= 2000
              }) else { throw LeadHandbackError.invalid }
    }
}

/// Only a read of the existing delegation files; no intake, claim, retry or new queue.
public struct DelegationCompletionObservation: Sendable {
    public var requests: [DelegationRequest]
    public var receipts: [ExternalDelegationReceipt]

    public var handbacks: [LeadHandbackReceipt] = []
    public var settledHandbacks: [LeadHandbackReceipt] = []
    public var reports: [DelegationReport] = []
    public var reportedReceipts: [ExternalDelegationReceipt] = []

    public init(requests: [DelegationRequest] = [], receipts: [ExternalDelegationReceipt] = []) {
        self.requests = requests
        self.receipts = receipts
    }

    mutating func include(_ receipt: ExternalDelegationReceipt) {
        switch receipt.state {
        case .received, .approved, .started, .unknown: receipts.append(receipt)
        // Work without a result stays open for its lead for as long as it counts as current.
        case .ended where receipt.stallReason() != nil: receipts.append(receipt)
        // A failed start asks its lead to send the work again.
        case .failedStart where receipt.stallReason() != nil: receipts.append(receipt)
        case .reported where receipt.report != nil: reportedReceipts.append(receipt)
        default: break
        }
    }

    /// Session ownership comes from stored delegation bindings, never report text or paths.
    public func permitsClosure(for session: SessionID, knownDelegations: Set<String>) -> Bool {
        let own = (handbacks + settledHandbacks).filter { $0.origin.identity.sessionID == session }
        guard own.allSatisfy(\.deliveryComplete) else { return false }
        let returned = reportedReceipts.filter { $0.sessionID == session.rawValue.uuidString }
        let known = knownDelegations.union(returned.map(\.id))
        return reports.filter { known.contains($0.delegationID) }.allSatisfy { report in
            guard let digest = try? LeadHandbackReceipt.identity(of: report) else { return false }
            return own.contains { $0.reportDigest == digest && $0.deliveryComplete }
        } && returned.allSatisfy { report in
            own.contains {
                $0.delegationID == report.id && $0.reportedOutcome.rawValue == report.report?.outcome
                    && $0.deliveryComplete
            }
        }
    }
}

public extension DelegationInbox {
    /// File access remains in the inbox adapter, off the caller's executor.
    func completionObservation() async throws -> DelegationCompletionObservation {
        try await Task.detached(priority: .utility) { try readCompletionObservation() }.value
    }
}

extension LeadHandbackReceipt {
    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// A tool retry may change JSON key order, filename and intake timestamp, not the returned work.
    /// Keep the original byte digest separately for the existing native report authorization.
    static func identity(of report: DelegationReport) throws -> String {
        let canonical = DelegationReport(
            delegationID: report.delegationID, summary: report.summary, outcome: report.outcome ?? .success,
            path: report.path, nextStep: report.nextStep, completesTicket: report.completesTicket,
            createdAt: Date(timeIntervalSince1970: 0),
        )
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try digest(encoder.encode(canonical))
    }

    static func fileName(_ digest: String) throws -> String {
        guard digest.count == 64, digest.allSatisfy({ $0.isHexDigit && !$0.isUppercase })
        else { throw LeadHandbackError.invalid }
        return "lead-handback-\(digest).json"
    }
}
