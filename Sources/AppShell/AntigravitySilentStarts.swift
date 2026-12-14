import CockpitInboxFeature
import CoreDomain
import Foundation

/// TC#326: `agy` may take its brief as start prompt and then do nothing, e.g. with a Claude model it does
/// not serve. Its tile never gets a thread and never shows "esc to cancel", so it stayed "Bereit" and its
/// delegation `started` for ever. A tile started with the prompt in this app run that shows neither a
/// thread nor work, nor reported, ends as a failed start after `wait` (`CockpitReportFollowUp.failedStart`).
@MainActor
enum AntigravitySilentStarts {
    /// Long enough for `agy` to load its model and show the first turn.
    static let wait: TimeInterval = 5 * 60
    static let reason = "Startfehler: Antigravity hat den Starttext angenommen, zeigt aber weder Thread "
        + "noch Arbeit. Das Modell läuft über Antigravity vermutlich nicht; mit anderem Modell oder "
        + "Anbieter neu delegieren. Die Session bleibt zur Prüfung offen."
    /// Tiles whose silent start ended as failed start: they show the failure, not "Bereit".
    static var failed: Set<SessionID> = []

    /// The started delegations whose worker is a prompted `agy` tile without thread and without work.
    static func delegations(
        _ receipts: [ExternalDelegationReceipt], worker: (ExternalDelegationReceipt) -> SessionID?,
        threadID: (SessionID) -> String?, prompted: Set<SessionID>, worked: Set<SessionID>,
    ) -> Set<String> {
        Set(receipts.compactMap { receipt in
            guard receipt.state == .started, let tile = worker(receipt), prompted.contains(tile),
                  !worked.contains(tile), threadID(tile) == nil else { return nil }
            return receipt.id
        })
    }
}

extension CockpitRootView {
    func silentAntigravityStarts(_ receipts: [ExternalDelegationReceipt]) -> Set<String> {
        let prompted = AntigravityStartPrompts.carried
        guard !prompted.isEmpty else { return [] }
        let activity = CodexScreenActivity.shared
        return AntigravitySilentStarts.delegations(
            receipts, worker: workerID(of:),
            threadID: { id in workspaceSessions.first { $0.id == id }?.threadID },
            // A dialog or question before the first turn waits on a person: no failed start.
            prompted: prompted, worked: Set(prompted.filter { activity.hasWorked($0) || activity.waiting[$0] != nil }),
        )
    }

    /// Marks the tiles of silent `agy` starts that ended failed, in this pass (`endedNow`) or before, so
    /// their status shows the failure; a tile seen working since then drops the mark.
    func markFailedAntigravityStarts(_ receipts: [ExternalDelegationReceipt], endedNow: Set<String>) {
        let activity = CodexScreenActivity.shared
        AntigravitySilentStarts.failed = Set(receipts.compactMap { receipt in
            let failed = endedNow.contains(receipt.id)
                || receipt.state == .failedStart && receipt.reason == AntigravitySilentStarts.reason
            return failed ? workerID(of: receipt) : nil
        }.filter { !activity.hasWorked($0) })
    }
}
