import Foundation

/// Worker links and orchestrator workers that keep the same undecided outcome are evaluated again
/// only every `interval`: each pass looked up the journal and re-derived the decision for all ~180
/// historical workers every 10 s (1704: the largest part of the delegation housekeeping on the main
/// thread). A changed decision, a report or a timeout is seen at most `interval` later.
@MainActor
enum CockpitEndedWorkerBackoff {
    static let interval: TimeInterval = 30
    private static var entries: [String: (
        decision: CockpitDelegationTerminalOutcome.Decision,
        repeats: Int,
        nextAt: Date,
    )] = [:]

    static func isDue(_ delegation: String, now: Date = Date()) -> Bool {
        (entries[delegation]?.nextAt ?? .distantPast) <= now
    }

    static func note(
        _ decision: CockpitDelegationTerminalOutcome.Decision,
        for delegation: String,
        now: Date = Date(),
    ) {
        guard decision == .wait || decision == .missingHandback else {
            entries[delegation] = nil
            return
        }
        let repeats = entries[delegation].map { $0.decision == decision ? $0.repeats + 1 : 0 } ?? 0
        entries[delegation] = (decision, repeats, repeats >= 2 ? now.addingTimeInterval(interval) : now)
    }

    static func reset() {
        entries.removeAll()
    }
}

extension CockpitRootView {
    /// The restoration pass runs on a timer: an unchanged "metadata unconfirmed" finding said nothing
    /// new and produced four identical lines per second (2451 in ten minutes, 28.10.2026).
    @MainActor private static var notedUnconfirmedReports: Set<String> = []

    @MainActor static func notesUnconfirmedReportOnce(_ delegation: String) -> Bool {
        notedUnconfirmedReports.insert(delegation).inserted
    }
}
