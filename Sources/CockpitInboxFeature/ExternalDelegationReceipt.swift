import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

/// What became of a delegation an agent outside the Cockpit asked for, readable with
/// `cockpit_delegation_status`. Each state names only what happened: `started` means the Cockpit
/// launched the worker's session; its thread, model and goal follow once observed.
public struct ExternalDelegationReceipt: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        /// The helper wrote the request; the app has not taken it yet.
        case received
        /// The approval rule admitted it; the worker is being started.
        case approved
        /// Not started; `reason` says why.
        case declined
        /// The worker's session exists.
        case started
        /// The start failed or its outcome is not known; never send the same work again blindly.
        case unknown
        /// The worker reported its result once; `report` holds it.
        case reported
        /// Handed to the project's lead, who decides; the Cockpit plans nothing more for it.
        case forwarded
        /// The worker's session is gone and no report exists; `reason` says what is known. Its work may
        /// exist, so never send the same work again blindly. A reopened session or a late report still
        /// settles it (`mayStillReport`).
        case ended
        case failedStart = "failed_start"
    }

    /// The worker's one result, as `cockpit_report` gave it; missing in receipts written before.
    public struct Report: Codable, Equatable, Sendable {
        public var outcome: String
        public var summary: String
        public var path: String?
        public var nextStep: String?
        public var completesTicket: Bool?
        public var reportedAt: Date

        /// The end report a stop wrote for a worker that had not reported (`CockpitStoppedWorkerReceipt`).
        public var isStopEndReport: Bool {
            outcome == DelegationOutcome.cancelled.rawValue && summary.contains(ExternalDelegationReceipt.stopEndMark)
        }
    }

    /// Every stop's end report says so; a worker's own report does not.
    static let stopEndMark = ", bevor er ein Ergebnis meldete."

    public static func isStopEndReport(_ report: DelegationReport) -> Bool {
        report.outcome == .cancelled && report.summary.contains(stopEndMark)
    }

    public let id: String
    public let externalAgentID: String
    public let workingDirectory: String
    public var state: State
    public var planID: String?
    public var dependsOn: [String]?
    public var workPackageID: OrchestrationWorkPackageID?
    /// The interfaces the contract promises ("Name: Form"); a dependent's brief lists them. Nil in older receipts.
    public var provides: [String]?
    public var reason: String?
    /// Set while an `approved` start waits in the terminal host's start queue for resources: it is
    /// queued and nothing started yet; its start follows by itself, so it must not be sent again.
    public var hostWait: String?
    /// Why a `received` request has not been planned yet, as the Cockpit last decided. Nil in older
    /// receipts; a separate field, since `reason` on `received` means the request was decided.
    public var waitingFor: String?
    public var allowOverlap: String?
    /// What the Cockpit noticed about a still `started` worker (ready without a report); never ends it.
    public var attention: String?
    public var stallClosedAt: Date?
    public var stallClosure: String?
    public var supersededBy: String?
    public var withdrawnAt: Date?
    public var supersededProof: String?
    /// The one request to report, kept here so a restart does not repeat it.
    public var reportNudgedAt: Date?
    /// The requester heard that this delegation needs a decision; it hears it once.
    public var ownerNotifiedAt: Date?
    public var projectID: String?
    public var sessionID: String?
    /// The tile that asked for this delegation (the helper's tile ID); nil from agents and in older receipts.
    public var requesterSessionID: String?
    public var requesterAccepts: Bool?
    /// The project's lead got this report for acceptance as text, without a handback package; its
    /// `cockpit_lead_decision` is then recorded on this receipt (`leadDecidesWithoutRequester`).
    public var leadAskedAt: Date?
    public var threadID: String?
    public var provider: String?
    /// The account asked for, and the one the worker's session actually runs on.
    public var requestedAccount: String?
    public var accountID: String?
    public var model: String?
    public var reasoning: String?
    /// The goal the worker was given; whether its CLI shows it is the worker's own record.
    public var goal: String?
    /// Missing in receipts written before, and while the worker is not yet being started.
    public var jevRecommendation: JevRecommendation?
    public var report: Report?
    /// The commit of a reported worker without a native Goal (Claude, OpenCode): its own worktree's HEAD,
    /// noted at the report or the first board check that still saw the worktree, so the board knows the
    /// commit after the worktree is cleaned up. A full 40-hex object ID only, never report text.
    public var workerCommit: String?
    /// An original accepted report recovered from native history, never a second worker report.
    public var legacyReportRecovery: LegacyReportRecoveryProvenance?
    /// The worker's measured cost and the lead's decision (D5); missing in receipts written before.
    public var cost: Cost?
    /// The operating mode and profile this delegation was planned with (SPAR-AC-10); nil means
    /// everyday, so everyday receipts form the measured baseline.
    public var spending: SpendingRecord?
    /// The order tree of a plan (SPAR-AC-5): every part with state, files and dependency; missing
    /// for a single task that names no plan.
    public var planTree: [PlanTreeEntry]?
    public var updatedAt: Date

    public init(request: DelegationRequest, state: State = .received, now: Date = Date()) {
        id = request.id
        externalAgentID = request.externalAgentID ?? ""
        workingDirectory = request.workingDirectory
        self.state = state
        planID = request.planID
        dependsOn = request.dependsOn
        provides = request.contract?.provides
        provider = request.provider
        requestedAccount = request.account
        requesterSessionID = request.sessionID
        requesterAccepts = request.requesterAccepts
        goal = request.goal
        allowOverlap = request.allowOverlap.map(Self.redactedSummary)
        updatedAt = now
    }

    public var leadDecidesWithoutRequester: Bool {
        guard requesterSessionID == nil, !externalAgentID.isEmpty else { return false }
        return leadAskedAt != nil || (externalAgentID == DelegationInbox.boardStartAgentID
            && ["claude", "opencode"].contains(provider ?? ""))
    }

    /// Replaced by a newer delegation of its lead (`supersededBy`): settled, whatever its state says.
    public var isSuperseded: Bool {
        supersededBy != nil
    }

    /// A worker can still hand its one report back: running, or lost and possibly reopened.
    public var mayStillReport: Bool {
        report == nil && [.started, .ended, .failedStart].contains(state)
    }

    @discardableResult
    public mutating func record(_ report: DelegationReport, now: Date = Date()) -> Bool {
        guard self.report == nil || self.report?.isStopEndReport == true && !Self.isStopEndReport(report)
        else { return false }
        state = .reported
        attention = nil
        self.report = .init(
            outcome: (report.outcome ?? .success).rawValue, summary: Self.redactedSummary(report.summary),
            path: report.path, nextStep: report.nextStep.map(Self.redactedSummary),
            completesTicket: report.completesTicket, reportedAt: now,
        )
        updatedAt = now
        return true
    }

    /// At most 1200 characters, with token-like secrets replaced: the receipt is readable by
    /// whoever holds the agent ID and must not carry credentials a worker happened to echo.
    public static func redactedSummary(_ text: String) -> String {
        let patterns = [
            #"(?i)\b(sk|pk|rk)[-_][A-Za-z0-9_-]{12,}"#, #"\bgh[pousr]_[A-Za-z0-9]{20,}"#,
            #"\bgithub_pat_[A-Za-z0-9_]{20,}"#,
            #"\bxox[abprs]-[A-Za-z0-9-]{10,}"#, #"\bAKIA[0-9A-Z]{16}\b"#, #"(?i)\bbearer\s+[A-Za-z0-9._~+/=-]{12,}"#,
            #"(?i)\b(password|passwort|secret|token|api[_-]?key)\s*[:=]\s*\S+"#,
        ]
        let redacted = patterns.reduce(text) {
            $0.replacingOccurrences(of: $1, with: "[entfernt]", options: .regularExpression)
        }
        guard redacted.count > 1200 else { return redacted }
        return String(redacted.prefix(1199)) + "…"
    }

    static func fileName(_ id: String) -> String {
        "delegation-\(id).json"
    }

    /// A declared agent name: 1–80 ASCII letters, digits, `-` or `_`.
    public static func isValidAgentID(_ id: String) -> Bool {
        ExternalAgentIdentity.isValid(id)
    }

    /// Delegation IDs are short hex names; nothing else becomes part of a file name.
    public static func isValidID(_ id: String) -> Bool {
        (1 ... 64).contains(id.count) && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }
}
