import CoreDomain
import Foundation

/// What an entry asks of the user. Only `decision` is a notification in the default view.
public enum InboxAttention: String, Codable, Sendable {
    case decision, informational, receipt
}

public extension InboxEvent {
    /// A native instruction's delivery state while no outcome is known. It is a receipt, not news;
    /// the instruction journal decides when it becomes `failed`, and only then does the user hear of it.
    var isDeliveryReceipt: Bool {
        id.hasPrefix("instruction|") && [.working, .unknown].contains(status)
    }

    /// An external note whose delivery window already expired cannot be rescued by the user.
    var isExpiredDeliveryFailure: Bool {
        id.hasPrefix("external-note-failed|") && body.contains("NOTE_DELIVERY_EXPIRED")
    }

    /// Operational delivery and escalation notices that age out faster than general failures.
    var isTransientOperationalFailure: Bool {
        status == .failed && (
            id.hasPrefix("instruction|") || id.hasPrefix("external-note-failed|")
                || id.hasPrefix("worker-report-stuck|") || id.hasPrefix("board-ready-overdue|")
        )
    }

    var attention: InboxAttention {
        if isDeliveryReceipt || isExpiredDeliveryFailure {
            return .receipt
        }
        switch status {
        case .waiting, .failed: return .decision
        case .working where kind == .decision: return .decision
        default: return .informational
        }
    }
}

/// The archive and close operations one hygiene pass applies. Nothing is ever deleted.
public struct InboxHygienePlan: Equatable, Sendable {
    /// Dispositions that become `archived`.
    public var archive: Set<String> = []
    /// Waiting questions closed as `superseded` (and archived).
    public var supersede: Set<String> = []
    /// Representative failure → number of equal failures it stands for.
    public var groupedCounts: [String: Int] = [:]

    public init() {}

    public var isEmpty: Bool {
        archive.isEmpty && supersede.isEmpty && groupedCounts.isEmpty
    }
}

public struct InboxHygieneReport: Equatable, Sendable {
    public var archived: Int
    public var superseded: Int
    public var grouped: Int

    public init(archived: Int = 0, superseded: Int = 0, grouped: Int = 0) {
        self.archived = archived
        self.superseded = superseded
        self.grouped = grouped
    }

    public var isEmpty: Bool {
        archived == 0 && superseded == 0 && grouped == 0
    }
}

/// Pure rules that keep the inbox to what needs a decision. A second pass over the result plans
/// nothing: every rule acts only on `normal` entries the user did not restore.
public enum InboxHygiene {
    /// Answered/resolved entries stay visible briefly so the user sees the outcome.
    public static let settledGrace: TimeInterval = 10 * 60
    /// Operational delivery/escalation failures (instruction, stuck report, overdue board) age out quickly.
    public static let transientFailureStaleAfter: TimeInterval = 2 * 60 * 60
    /// Unresolved non-decision states, and the completions the "Abschlüsse" overview shows.
    public static let staleAfter: TimeInterval = 24 * 60 * 60

    public static func plan(
        _ items: [InboxItem], now: Date, context: InboxHygieneContext = .init(),
    ) -> InboxHygienePlan {
        let managed = items.filter { isManaged($0, now: now) }
        var plan = InboxHygienePlan()
        for item in managed where expires(item.event, now: now) {
            plan.archive.insert(item.id)
        }
        reconcileLiveState(managed.filter { !plan.archive.contains($0.id) }, now: now, context: context, into: &plan)
        let completions = items.filter { $0.id.hasPrefix("completion|") }.map(\.event)
        supersedeQuestions(managed.filter { !plan.archive.contains($0.id) }, completions: completions, into: &plan)
        groupFailures(managed.filter { !plan.archive.contains($0.id) && $0.event.status == .failed }, into: &plan)
        return plan
    }

    /// A restored, ignored, snoozed or already archived entry is the user's choice and stays as it is.
    public static func isManaged(_ item: InboxItem, now: Date) -> Bool {
        let disposition = item.disposition
        return disposition.visibility == .normal && disposition.restoredAt == nil
            && !(disposition.snoozedUntil.map { $0 > now } ?? false)
    }

    static func expires(_ event: InboxEvent, now: Date) -> Bool {
        let age = now.timeIntervalSince(event.updatedAt)
        if event.isDeliveryReceipt || event.isExpiredDeliveryFailure {
            return true
        }
        switch event.status {
        case .superseded:
            // Expiry receipts must remain visible and renew on source activity. Dispositions do not
            // record who archived an entry, so renewal cannot safely undo an automatic archive later.
            return event.kind != .decision && !event.id.hasPrefix("work-package|")
                && !event.id.hasPrefix("lead-handback|")
        case .informational:
            return true
        case .resolved:
            return age >= (event.id.hasPrefix("completion|") ? staleAfter : settledGrace)
        case .working, .unknown, .failed:
            if event.isTransientOperationalFailure {
                return age >= transientFailureStaleAfter
            }
            if event.id.hasPrefix("work-package|"), event.isOpen {
                return false // InboxExpiry records the 48h expiry and retains its reason.
            }
            // A pending orchestrator decision and an open question never age out; they need the user.
            return ![.decision, .question].contains(event.kind) && age >= staleAfter
        case .waiting:
            return false
        }
    }

    /// A session's goal end or a newer question of the same session closes its older open questions;
    /// equal questions asked at the same moment collapse into one. Closing the tile is handled where
    /// the session bindings are known (`CockpitInboxProjection.supersedeReboundQuestions`).
    static func supersedeQuestions(
        _ items: [InboxItem], completions: [InboxEvent], into plan: inout InboxHygienePlan,
    ) {
        let questions = items.filter { $0.event.kind == .question && $0.event.status == .waiting }
        for (session, group) in Dictionary(grouping: questions, by: { $0.event.source.sessionID }) {
            guard let session else { continue }
            let finished = completions.filter { $0.source.sessionID == session }.map(\.createdAt).max()
            let newest = group.map(\.event.createdAt).max() ?? .distantPast
            var keptBodies: Set<String> = []
            for item in group.sorted(by: { $0.id < $1.id }) {
                let event = item.event
                let closedByGoal = finished.map { $0 > event.createdAt } ?? false
                let older = event.createdAt < newest
                let duplicate = !older && !keptBodies.insert(event.body).inserted
                if closedByGoal || older || duplicate {
                    plan.supersede.insert(item.id)
                    plan.archive.insert(item.id)
                }
            }
        }
    }

    /// Equal failures of one session become one entry with a counter; the newest one represents them.
    /// A failure without a session (a project-targeted scheduled run) stays alone: equal wording of
    /// different projects or schedules is not the same failure.
    static func groupFailures(_ items: [InboxItem], into plan: inout InboxHygienePlan) {
        let groups = Dictionary(grouping: items.filter { $0.event.source.sessionID != nil }) { item in
            [
                item.event.source.sessionID?.rawValue.uuidString ?? "", item.event.kind.rawValue,
                item.event.title, item.event.body,
            ].joined(separator: "\u{1F}")
        }
        for group in groups.values where group.count > 1 {
            let ordered = group.sorted { ($0.event.updatedAt, $0.id) > ($1.event.updatedAt, $1.id) }
            guard let representative = ordered.first else { continue }
            plan.groupedCounts[representative.id] = group.reduce(0) { $0 + ($1.disposition.groupedCount ?? 1) }
            for item in ordered.dropFirst() {
                plan.archive.insert(item.id)
            }
        }
    }
}
