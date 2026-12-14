import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

enum CockpitUnansweredWorkers {
    enum Delivery: Equatable {
        case delivered
        case pending
        case unproven
        case notApplicable
    }

    enum Verdict: Equatable {
        case close(String)
        /// No report exists yet: persist this one first; the close follows once it was delivered.
        case persistReport(DelegationOutcome)
        case keep(String)

        var keeps: Bool {
            if case .keep = self {
                return true
            }
            return false
        }
    }

    struct Facts: Equatable {
        var reported = false
        var outcome: DelegationOutcome?
        var reportedAt: Date?
        /// The persisted start of this rest (`CockpitWorkerRestStarts`); survives a restart.
        var restingSince: Date?
        var goal: SessionGoalSnapshot.State?
        var status: SessionStatus = .ready
        var processRunning = false
        var lastInput: Date?
        /// The first live guard holding the tile (focus, question, input, approval, own workers).
        var guardReason: String?
        var worktreeClean: Bool?
        var delivery: Delivery = .unproven
        var changesRequested = false
        /// A report file or receipt exists although the link is not reported yet: it is on its way.
        var reportInFlight = false
        var accepted = false
    }

    static let acceptedReason = "Abgenommen; Schließfrist abgelaufen"

    static func busyReason(_ status: SessionStatus) -> String {
        "Worker arbeitet oder wartet (\(status.shortTitle))"
    }

    /// A status that may still run something holds; a failed tile runs nothing and rests.
    static func busyHold(_ status: SessionStatus) -> String? {
        status.mayBeBusy ? busyReason(status) : nil
    }

    static let closeReason = "Fertig; Lead-Entscheidung offen, Schließfrist abgelaufen"
    static let stoppedReason = "Gestoppt; Lead-Entscheidung offen, Schließfrist abgelaufen"

    /// Nothing runs and nothing waits for the user: done, ready, stopped, scope-stopped or put to sleep.
    static func rests(_ status: SessionStatus) -> Bool {
        switch status {
        case .done, .ready, .stopped, .scopeStopped, .sleeping: true
        default: false
        }
    }

    static func settles(_ status: SessionStatus, processRunning: Bool) -> Bool {
        rests(status) || status == .failed && !processRunning
    }

    static func verdict(_ facts: Facts, delay: TimeInterval, now: Date) -> Verdict {
        guard delay.isFinite, delay >= 0 else { return .keep("keine gültige Schließfrist") }
        guard settles(facts.status, processRunning: facts.processRunning) else {
            return .keep(facts.status == .failed ? "Fehlerstatus, CLI läuft noch" : busyReason(facts.status))
        }
        if let reason = facts.guardReason {
            return .keep(reason)
        }
        guard !facts.changesRequested else { return .keep("Lead verlangt Änderungen") }
        let verdict = facts.reported
            ? reported(facts, delay: delay, now: now) : unreported(facts, delay: delay, now: now)
        // Checked last: it is the only fact that needs Git.
        guard verdict.keeps || facts.worktreeClean == true else {
            let dirty = facts.worktreeClean == false
            return .keep(dirty ? "Worktree hat uncommittete Änderungen" : "Worktree nicht lesbar")
        }
        return verdict
    }

    private static func reported(_ facts: Facts, delay: TimeInterval, now: Date) -> Verdict {
        let success = (facts.outcome ?? .success) == .success
        if !facts.accepted, let hold = unacceptedHold(facts, success: success) {
            return .keep(hold)
        }
        guard let reportedAt = facts.reportedAt else { return .keep("Berichtszeit unbekannt") }
        // A rest that began before the report (a stopped worker's end report) counts from its start.
        let since = min(reportedAt, facts.restingSince ?? reportedAt)
        return due(since: since, facts: facts, delay: delay, now: now, verdict: .close(
            facts.accepted ? acceptedReason : success ? closeReason : stoppedReason,
        ))
    }

    private static func unacceptedHold(_ facts: Facts, success: Bool) -> String? {
        switch facts.delivery {
        case .delivered, .notApplicable: break
        case .pending: return "Berichtszustellung an den Lead offen"
        case .unproven: return "Berichtszustellung an den Lead nicht belegt"
        }
        // A cleared goal ("absent", or "unknown" once later turns pushed the notice out) is done as well.
        guard success, ![.complete, .absent, .unknown].contains(facts.goal) else { return nil }
        return "Ziel nicht abgeschlossen (\(facts.goal?.rawValue ?? "nicht lesbar"))"
    }

    private static func unreported(_ facts: Facts, delay: TimeInterval, now: Date) -> Verdict {
        guard !facts.reportInFlight else { return .keep("Bericht wird zugestellt") }
        let stopped = !facts.processRunning
            && ([.stopped, .sleeping].contains(facts.status) || isScopeStopped(facts.status))
        let finished = facts.goal == .complete
        guard stopped || finished else { return .keep("kein Bericht; Worker nicht beendet") }
        guard let since = facts.restingSince else { return .keep("Ruhe beginnt") }
        return due(since: since, facts: facts, delay: delay, now: now, verdict: .persistReport(
            finished ? .success : .cancelled,
        ))
    }

    /// The delay runs from the rest's start; a later input restarts it.
    private static func due(since: Date, facts: Facts, delay: TimeInterval, now: Date, verdict: Verdict) -> Verdict {
        let closesAt = max(since, facts.lastInput ?? since).addingTimeInterval(delay)
        return now >= closesAt ? verdict : .keep("Frist bis \(closesAt.formatted(date: .omitted, time: .shortened))")
    }

    private static func isScopeStopped(_ status: SessionStatus) -> Bool {
        if case .scopeStopped = status {
            return true
        }
        return false
    }

    /// The report persisted for a worker that ended without one; the lead receives it like any report.
    static func persistedReport(delegationID: String, outcome: DelegationOutcome, path: String?) -> DelegationReport {
        let summary = outcome == .success
            ? "Natives Ziel abgeschlossen, aber ohne formalen Bericht (cockpit_report). Ergebnis bitte im Branch "
            + "prüfen; die Worker-Kachel schließt nach der Schließfrist, Worktree und Branch bleiben."
            : "Der Worker wurde gestoppt, ohne ein Ergebnis zu melden. Worktree und Branch bleiben zur Prüfung; "
            + "die Worker-Kachel schließt nach der Schließfrist."
        return DelegationReport(delegationID: delegationID, summary: summary, outcome: outcome, path: path)
    }
}

/// When each lead worker's current rest began, by delegation, kept across restarts: otherwise every
/// restart would reset the close delay of a worker without a report time.
@MainActor
final class CockpitWorkerRestStarts {
    static let shared = CockpitWorkerRestStarts()
    static let key = "cockpit.sessions.worker-rest-starts"

    private(set) var starts: [String: Date]
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .cockpit) {
        self.defaults = defaults
        starts = defaults.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([String: Date].self, from: $0) } ?? [:]
    }

    func observe(_ delegationID: String, status: SessionStatus, now: Date = Date()) -> Date? {
        if CockpitUnansweredWorkers.rests(status) {
            if starts[delegationID] == nil {
                starts[delegationID] = now
                save()
            }
        } else if status.isBusy || [.waiting, .unavailable].contains(status),
                  starts.removeValue(forKey: delegationID) != nil {
            save()
        }
        return starts[delegationID]
    }

    func retain(_ delegations: Set<String>) {
        let kept = starts.filter { delegations.contains($0.key) }
        guard kept.count != starts.count else { return }
        starts = kept
        save()
    }

    private func save() {
        defaults.set(try? JSONEncoder().encode(starts), forKey: Self.key)
    }
}
