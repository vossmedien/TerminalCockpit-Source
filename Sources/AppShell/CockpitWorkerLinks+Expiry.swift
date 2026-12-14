import CoreDomain
import Foundation

extension CockpitWorkerLinks {
    /// A waiting input whose target does not start expires after this long. The sender hears it
    /// through the instruction receipt and the orchestration event; the entry is removed exactly
    /// once and never sent. Twenty-four hours follows the reference's remote queue and is long
    /// enough for a stopped/sleeping tile to be started by the user or a schedule.
    static let waitingInputTTL: TimeInterval = 24 * 60 * 60

    /// Removes expired entries; `targetStarting` is the caller's live check that the tile will
    /// still start (running, starting, restoring or a planned launch). A recent input is untouched.
    @discardableResult
    func expireWaitingInputs(
        now: Date = Date(), targetStarting: (SessionID, CockpitQueuedInput) -> Bool,
    ) -> [(session: SessionID, input: CockpitQueuedInput)] {
        var expired: [(SessionID, CockpitQueuedInput)] = []
        for (session, entries) in queuedInputs {
            let kept = entries.filter { entry in
                guard let queuedAt = entry.queuedAt,
                      now.timeIntervalSince(queuedAt) >= Self.waitingInputTTL,
                      !targetStarting(session, entry) else { return true }
                expired.append((session, entry))
                return false
            }
            if kept.count != entries.count {
                queuedInputs[session] = kept.isEmpty ? nil : kept
            }
        }
        if !expired.isEmpty {
            save()
        }
        return expired
    }
}
