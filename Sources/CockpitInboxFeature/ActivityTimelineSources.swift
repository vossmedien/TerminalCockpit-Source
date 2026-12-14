import CoreDomain
import Foundation
import PersistenceAPI

/// The existing records the history is read from (README Entscheidung 2: no new storage). The caller
/// loads them; `events` projects them into rows without reading anything itself.
public struct ActivityTimelineSources: Sendable {
    /// A delegation receipt with what the receipt itself does not carry.
    public struct Task: Sendable {
        public var receipt: ExternalDelegationReceipt
        public var project: String
        public var title: String
        /// When the delegation was received; receipts only keep their last update.
        public var receivedAt: Date

        public init(receipt: ExternalDelegationReceipt, project: String, title: String, receivedAt: Date) {
            self.receipt = receipt
            self.project = project
            self.title = title
            self.receivedAt = receivedAt
        }
    }

    /// One stored lead decision (`LeadHandbackReceipt.decisions`, from `cockpit_lead_decision` or the native
    /// review turn) with what the decision itself does not carry. `sequence` is its index in the receipt:
    /// one revision can be decided more than once (delivery gate, then accepted).
    public struct LeadDecision: Sendable {
        public var delegationID: String
        public var sequence: Int
        public var decision: LeadHandbackDecision
        public var project: String
        /// The lead's session, for the session history column.
        public var sessionID: String?
        public var at: Date

        public init(
            delegationID: String, sequence: Int, decision: LeadHandbackDecision, project: String, at: Date,
            sessionID: String? = nil,
        ) {
            self.delegationID = delegationID
            self.sequence = sequence
            self.decision = decision
            self.project = project
            self.at = at
            self.sessionID = sessionID
        }
    }

    /// A mirrored session message (`CompanionSessionHistoryEntry` in AppShell).
    public struct Message: Sendable {
        public var id: String
        public var at: Date
        public var project: String
        public var sessionID: String
        public var session: String
        public var isReport: Bool
        public var text: String

        public init(
            id: String, at: Date, project: String, sessionID: String, session: String, isReport: Bool,
            text: String,
        ) {
            self.id = id
            self.at = at
            self.project = project
            self.sessionID = sessionID
            self.session = session
            self.isReport = isReport
            self.text = text
        }
    }

    public var completions: [WorkerCompletionRecord]
    public var tasks: [Task]
    public var leadDecisions: [LeadDecision]
    /// Jev's decision log; only verdicts that acted become rows (`ActivityTimelineEvent.acted`).
    public var jevDecisions: [DecisionRecord]
    public var releases: [ActivityTimelineReleaseRecord]
    public var messages: [Message]

    public init(
        completions: [WorkerCompletionRecord] = [], tasks: [Task] = [], leadDecisions: [LeadDecision] = [],
        jevDecisions: [DecisionRecord] = [], releases: [ActivityTimelineReleaseRecord] = [],
        messages: [Message] = [],
    ) {
        self.completions = completions
        self.tasks = tasks
        self.leadDecisions = leadDecisions
        self.jevDecisions = jevDecisions
        self.releases = releases
        self.messages = messages
    }

    /// A completion record wins over the report in its receipt; the report only fills the gap until
    /// the worker's tile closes.
    public var events: [ActivityTimelineEvent] {
        let recorded = Set(completions.map(\.id))
        let reports = tasks.compactMap { task -> ActivityTimelineEvent? in
            recorded.contains(task.receipt.id) ? nil : ActivityTimelineEvent(report: task)
        }
        return completions.map(ActivityTimelineEvent.init(completion:))
            + tasks.map(ActivityTimelineEvent.init(task:)) + reports
            + leadDecisions.map(ActivityTimelineEvent.init(leadDecision:))
            + jevDecisions.filter(ActivityTimelineEvent.acted).map(ActivityTimelineEvent.init(jev:))
            + releases.map(ActivityTimelineEvent.init(release:))
            + messages.map(ActivityTimelineEvent.init(message:))
    }
}

extension ActivityTimelineEvent {
    init(completion record: WorkerCompletionRecord) {
        let result: ActivityTimelineResult = switch record.result {
        case .success: .success
        case .partial: .partial
        case .aborted: .aborted
        }
        self.init(
            id: "completion|" + record.id, at: record.endedAt, kind: .completion, project: record.project,
            title: record.title, projectID: record.projectID?.rawValue.uuidString,
            sessionID: record.sessionID?.rawValue.uuidString, delegationIDs: [record.id],
            references: Set(record.branch.map { [Self.branchReference($0)] } ?? []),
            detail: record.summary, result: result,
        )
    }

    init(task: ActivityTimelineSources.Task) {
        let receipt = task.receipt
        let decision = receipt.jevRecommendation?.decisionID.map(Self.decisionReference)
        self.init(
            id: "task|" + receipt.id, at: task.receivedAt, kind: .task, project: task.project, title: task.title,
            projectID: receipt.projectID, sessionID: receipt.sessionID, delegationIDs: [receipt.id],
            references: Set(decision.map { [$0] } ?? []), detail: receipt.goal,
            result: receipt.mayStillReport ? .pending : nil,
        )
    }

    init?(report task: ActivityTimelineSources.Task) {
        guard let report = task.receipt.report else { return nil }
        let outcome = DelegationOutcome(reported: report.outcome)
        let result: ActivityTimelineResult = switch WorkerCompletionRecord.Result(outcome) {
        case .success: .success
        case .partial: .partial
        case .aborted: .aborted
        }
        self.init(
            id: "completion|" + task.receipt.id, at: report.reportedAt, kind: .completion, project: task.project,
            title: task.title, projectID: task.receipt.projectID, sessionID: task.receipt.sessionID,
            delegationIDs: [task.receipt.id],
            references: Set(Self.branch(report.path).map { [Self.branchReference($0)] } ?? []),
            detail: ExternalDelegationReceipt.redactedSummary(report.summary), result: result,
        )
    }

    init(leadDecision entry: ActivityTimelineSources.LeadDecision) {
        let decision = entry.decision
        let result: ActivityTimelineResult = switch decision.outcome {
        case .accepted: .accepted
        case .changesRequested: .changesRequested
        case .externalDeliveryGate: .held
        }
        self.init(
            id: "decision|\(entry.delegationID)|\(entry.sequence)", at: entry.at, kind: .decision,
            project: entry.project, title: ExternalDelegationReceipt.redactedSummary(decision.reason),
            sessionID: entry.sessionID, delegationIDs: [entry.delegationID],
            detail: ExternalDelegationReceipt.redactedSummary(decision.nextAction), result: result,
        )
    }

    init(jev record: DecisionRecord) {
        self.init(
            id: "jev|" + record.id.uuidString, at: record.at, kind: .jevDecision, project: record.project,
            title: Self.label(record.site) + ": " + record.verdict, sessionID: record.sessionID,
            references: [Self.decisionReference(record.id.uuidString)], detail: record.excerpt,
        )
    }

    init(message: ActivityTimelineSources.Message) {
        self.init(
            id: "message|" + message.id, at: message.at, kind: .message, project: message.project,
            title: message.session, sessionID: message.sessionID,
            detail: ExternalDelegationReceipt.redactedSummary(message.text), result: nil,
        )
    }

    /// A live verdict acted unless every observed effect says it was prevented, fell back or failed;
    /// shadow and off verdicts never acted.
    static func acted(_ record: DecisionRecord) -> Bool {
        guard record.mode == .live else { return false }
        guard let effects = record.effects, !effects.isEmpty else { return true }
        return effects.contains { ![.prevented, .fallback, .failed].contains($0.status) }
    }

    /// A report's `path` names a worktree, a branch or a file; only a branch-like value joins releases.
    static func branch(_ path: String?) -> String? {
        guard let path, !path.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("~"),
              !path.contains(where: \.isWhitespace) else { return nil }
        return path
    }

    static func label(_ site: DecisionSite) -> String {
        switch site {
        case .questionKind: "Art der Rückfrage"
        case .sessionState: "Sessionstand"
        case .responder: "Wer antwortet"
        case .turnEnd: "Turnende"
        case .approval: "Freigabe"
        case .sessionStart: "Sessionstart"
        }
    }
}
