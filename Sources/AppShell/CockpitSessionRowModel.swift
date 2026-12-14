import CoreDomain
import Foundation
import Observation

/// One session's slice of `CockpitSessionPresentationFacts` as its own observable value (TC#79). A
/// tile, chip or sidebar row reads only its row: a change of session A wakes the readers of A, not
/// every reader of a dictionary over all sessions (1907: ~6 canvas bodies/s through the background
/// work environment). `update` compares every field before writing, so an unchanged row keeps its
/// values and its identity, and its readers see no change.
@MainActor
@Observable
final class CockpitSessionRowModel {
    let id: SessionID
    private(set) var status: SessionStatus?
    /// The status without the counts of a running turn (`.subagents(3)` → `.subagents(1)`): lists,
    /// filters and counters over many sessions read this, so a count moving inside one kind stays quiet.
    private(set) var quietStatus: SessionStatus?
    private(set) var signals: SessionStatus.Signals?
    private(set) var background: SessionBackgroundWork?
    private(set) var subagents: SessionSubagentSummary?
    /// "Kind: label" of the running background work, without its event times: the sidebar's line.
    private(set) var runningLabels: [String] = []
    /// Writes that changed a field; tests read it to prove an untouched row stayed untouched.
    @ObservationIgnored private(set) var changes = 0

    init(id: SessionID, facts: CockpitSessionPresentationFacts?) {
        self.id = id
        update(from: facts)
        changes = 0
    }

    /// Sets the fields that differ from `facts`; nil clears the row (the session left the facts).
    @discardableResult
    func update(from facts: CockpitSessionPresentationFacts?) -> Bool {
        let status = facts?.statuses[id]
        let background = facts?.background[id]
        var changed = false
        if self.status != status {
            self.status = status
            changed = true
        }
        let quiet = status.map(Self.quiet)
        if quietStatus != quiet {
            quietStatus = quiet
            changed = true
        }
        let signals = facts?.signals[id]
        if self.signals != signals {
            self.signals = signals
            changed = true
        }
        if self.background != background {
            self.background = background
            changed = true
        }
        let subagents = facts?.subagents[id]
        if self.subagents != subagents {
            self.subagents = subagents
            changed = true
        }
        let labels = background?.running.map { "\($0.kind.title): \($0.label)" } ?? []
        if runningLabels != labels {
            runningLabels = labels
            changed = true
        }
        if changed {
            changes += 1
        }
        return changed
    }

    /// No field holds a value: the session is not part of the facts.
    var isEmpty: Bool {
        status == nil && signals == nil && background == nil && subagents == nil
    }

    /// The same kind of status without its count.
    nonisolated static func quiet(_ status: SessionStatus) -> SessionStatus {
        switch status {
        case .subagents: .subagents(1)
        case .background: .background(1)
        default: status
        }
    }
}

/// What a region hands its subtree instead of dictionaries over all sessions: a lookup that stays
/// equal while it names the same rows. The primary window reads the shared `CockpitSessionRows`;
/// another window, previews and tests read a fixed facts value.
struct CockpitSessionRowLookup: Equatable {
    private let rows: CockpitSessionRows?
    private let facts: CockpitSessionPresentationFacts?

    static let empty = Self(rows: nil, facts: nil)

    static func rows(_ rows: CockpitSessionRows) -> Self {
        .init(rows: rows, facts: nil)
    }

    static func facts(_ facts: CockpitSessionPresentationFacts) -> Self {
        .init(rows: nil, facts: facts)
    }

    @MainActor func status(_ id: SessionID) -> SessionStatus? {
        rows.map { $0.row(id).status } ?? facts?.statuses[id]
    }

    @MainActor func quietStatus(_ id: SessionID) -> SessionStatus? {
        rows.map { $0.row(id).quietStatus } ?? facts?.statuses[id].map(CockpitSessionRowModel.quiet)
    }

    @MainActor func background(_ id: SessionID) -> SessionBackgroundWork? {
        rows.map { $0.row(id).background } ?? facts?.background[id]
    }

    @MainActor func subagents(_ id: SessionID) -> SessionSubagentSummary? {
        rows.map { $0.row(id).subagents } ?? facts?.subagents[id]
    }

    @MainActor func runningLabels(_ id: SessionID) -> [String] {
        if let rows {
            return rows.row(id).runningLabels
        }
        return facts?.background[id]?.running.map { "\($0.kind.title): \($0.label)" } ?? []
    }

    /// Statuses of `ids` as one dictionary for callers that take one; reading it depends on each row.
    @MainActor func statuses(_ ids: some Sequence<SessionID>, quiet: Bool = false) -> [SessionID: SessionStatus] {
        var result: [SessionID: SessionStatus] = [:]
        for id in ids {
            result[id] = quiet ? quietStatus(id) : status(id)
        }
        return result
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        if lhs.rows != nil || rhs.rows != nil {
            return lhs.rows === rhs.rows
        }
        return lhs.facts == rhs.facts
    }
}
