import CockpitInboxFeature
import CoreDomain
import Foundation

/// A worker's first brief that was not typed when the app ended stays a waiting delivery: its
/// journal record keeps phase `waiting`, the next launch queues it again for the same tile
/// (`restoreNativeInputs`), and a record that had begun sending becomes `unknown` and is never typed a
/// second time. Until the tile is connected to its process again, the delegation's receipt says what
/// the brief waits for (`attention`, read as `stalled` by `cockpit_delegation_status`); on 12.11.2026
/// such a brief stayed unseen and its requester was told "no report" (TC#65). A brief held by an
/// unready input in a connected tile is a different wait with its own notice (TC#67), not this one.
@MainActor
enum CockpitFirstBriefWait {
    static let intentPrefix = "worker-handoff:"
    static let notice = "Erstauftrag wird gehalten: beim Neustart noch nicht zugestellt"
    static let reason = notice + ". Er wird genau einmal zugestellt, sobald der Start freigegeben und die Kachel "
        + "wieder mit ihrem Prozess verbunden ist; bleibt es dabei, die Session wieder öffnen."

    /// After a release the tiles reattach within seconds; only a brief still disconnected then waits.
    static let reattachGrace: TimeInterval = 30
    /// How long after the launch the requester hears, once per run, that the brief still waits.
    static let ownerDelay: TimeInterval = 600

    /// Delegations whose notice stands or that ended (`held`), those cleared after it (`settled`) and
    /// those whose requester was told (`told`). A receipt that is missing, on its way to `started`
    /// or carries another notice is read again on the next pass.
    private static var held: Set<String> = [], settled: Set<String> = [], told: Set<String> = []

    static func delegationID(_ record: NativeInstructionRecord) -> String? {
        let intent = record.receipt.intentID
        return intent.hasPrefix(intentPrefix) ? String(intent.dropFirst(intentPrefix.count)) : nil
    }

    /// A worker whose first brief was never typed owes no report yet: nobody is asked for one.
    static func isWaiting(_ delegation: String, records: [String: NativeInstructionRecord]) -> Bool {
        records[intentPrefix + delegation]?.receipt.phase == .waiting
    }

    /// The worker's native CLI has not taken its first brief in yet: never typed or typing, or for Claude
    /// typed without proof (`submitted`, `unknown`) while `CockpitUndeliveredBriefs` still decides. Such a
    /// worker is not resting on its work, so nobody asks it for a report (TC#101). That decision sends the
    /// brief once more or shows it as undelivered (`noticed`); only then, after `acceptanceWait` should it
    /// never decide, and for engines that recovery does not cover, the old rule applies again.
    static func awaitsAcceptance(
        _ delegation: String, records: [String: NativeInstructionRecord], now: Date = Date(),
    ) -> Bool {
        guard let receipt = records[intentPrefix + delegation]?.receipt else { return false }
        switch receipt.phase {
        case .waiting, .sending: return true
        case .submitted, .unknown:
            guard receipt.target.engineIdentifier == "claude", let sentAt = receipt.sendingAt,
                  !CockpitUndeliveredBriefs.noticed.contains(receipt.intentID) else { return false }
            return now.timeIntervalSince(sentAt) < acceptanceWait
        default: return false
        }
    }

    /// A fallback well past `submittedSettle`, for a brief the reconciliation's passes reach late or never.
    static let acceptanceWait = 2 * CockpitUndeliveredBriefs.waitLimit

    /// The tile has no terminal. Only a brief queued before this launch waits for a restart; a new
    /// worker's terminal is merely not up yet. True when the receipt was written now.
    @discardableResult
    static func disconnected(
        _ record: NativeInstructionRecord, launchedAt: Date, after grace: TimeInterval = 0, now: Date = Date(),
        inbox: DelegationInbox = .standard,
    ) -> Bool {
        guard let delegation = delegationID(record), record.receipt.phase == .waiting,
              record.receipt.queuedAt < launchedAt, now.timeIntervalSince(launchedAt) >= grace,
              !held.contains(delegation) else { return false }
        guard let receipt = inbox.externalReceipt(id: delegation),
              ![.received, .approved].contains(receipt.state) else { return false }
        let ownNotice = receipt.attention?.hasPrefix(notice) == true
        // Another notice stands: this one follows when that is gone, so the receipt is read again.
        guard receipt.state != .started || receipt.attention == nil || ownNotice else { return false }
        held.insert(delegation)
        settled.remove(delegation)
        guard receipt.state == .started, !ownNotice else { return false }
        inbox.noteWorkerAttention(id: delegation, reason: reason)
        return true
    }

    /// True once per run: the brief still waits `ownerDelay` after the launch, so its requester is
    /// told the real reason instead of hearing nothing (or, as on 12.11.2026, "no report").
    static func owesOwnerNotice(_ receipt: ExternalDelegationReceipt, launchedAt: Date, now: Date) -> Bool {
        guard receipt.state == .started, receipt.report == nil, receipt.attention?.hasPrefix(notice) == true,
              now.timeIntervalSince(launchedAt) >= ownerDelay else { return false }
        return told.insert(receipt.id).inserted
    }

    /// The tile has its terminal again: this wait is over, and its notice leaves the receipt (also one
    /// left by an earlier run). A notice of another kind stays.
    static func connected(_ record: NativeInstructionRecord, inbox: DelegationInbox = .standard) {
        guard let delegation = delegationID(record) else { return }
        let wasHeld = held.remove(delegation) != nil
        guard settled.insert(delegation).inserted || wasHeld,
              var receipt = inbox.externalReceipt(id: delegation), receipt.state == .started,
              receipt.attention?.hasPrefix(notice) == true else { return }
        receipt.attention = nil
        receipt.updatedAt = Date()
        try? inbox.save(receipt)
    }
}
