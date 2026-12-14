import CockpitInboxFeature
import CodexRuntime
import CoreDomain
import Foundation
import ProjectFeature

/// What admission knows about one open, not yet acknowledged worker link's file claim.
struct WriterClaimFacts: Equatable {
    var delegationState: ExternalDelegationReceipt.State?
    var hasReport = false
    /// The lead sent the report back for changes: the same worker writes the same files again.
    var correctionPending = false
    var processRunning = false
    var sleeping = false
    /// The worker's link says it reported (any outcome); only a live process of it may still write.
    var linkReported = false
    /// The worker rests under its own restart lock (`restsStopped`): a reopen or restart lifts it.
    var stopped = false
    /// The delegation's report is the end report a stop wrote (`CockpitStoppedWorkerReceipt`), not the worker's.
    var stopReport = false
    var goneSince: Date?
}

extension WriterClaimRelease {
    /// The stop's end report until the reopened worker's own report replaces it.
    static func isStopReport(_ report: ExternalDelegationReceipt.Report?) -> Bool {
        report?.isStopEndReport == true
    }

    /// Reopened or restarted after a stop wrote its end report: it writes again and holds its files (TC#55).
    static func runsAgainAfterStop(_ facts: WriterClaimFacts) -> Bool {
        facts.stopReport && !facts.stopped && (facts.processRunning || facts.sleeping)
    }

    /// A launch claim needs its delegation and a session of exactly its planned ID (6a8ae434, 25.10.), whatever
    /// an unread correction state says. Queued starts and fresh receipts keep theirs.
    static func orphanReason(
        _ receipt: NativeInstructionReceipt, sessionLive: Bool, inbox: DelegationInbox = .standard, now: Date,
    ) -> String? {
        guard !sessionLive, [.unknown, .bound].contains(receipt.launchState),
              now.timeIntervalSince(receipt.updatedAt) >= processGoneGrace,
              inbox.externalReceipt(id: String(receipt.intentID.dropFirst("worker-handoff:".count))) == nil
        else { return nil }
        let session = receipt.target.sessionID.rawValue.uuidString.prefix(6).uppercased()
        return "Delegation archiviert, Session \(session) läuft nicht"
    }

    /// The host keys a tile's process `session-<id>` or `codex-cli-<account>-<id>`, as
    /// `hostsFrontend` addresses it. An unread host proves nothing and counts as serving.
    static func hostServes(_ session: SessionID, keys: Set<String>?) -> Bool {
        guard let keys else { return true }
        let id = session.rawValue.uuidString
        return keys.contains("session-" + id) || keys.contains { $0.hasPrefix("codex-cli-") && $0.hasSuffix("-" + id) }
    }
}
