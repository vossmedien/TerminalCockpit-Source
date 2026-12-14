import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature

/// TC#296 slice 1 (6.12.2026, build 2060): worker D61AEC90 reported "abbruch" for delegation fb4beef6 on 18.11.,
/// but that report stayed in quarantine, so its worker link never read as reported. Its later input (the
/// orchestrator's hand switches) then counted as owed work, and the limit pass woke the closed delegation on
/// another account. The durable delegation record decides instead: a closed delegation is never moved or
/// resumed by the limit pass, the group pass or the limited-goal resume, whatever input followed it.
extension CockpitRootView {
    /// The delegation this tile works for, when its durable record says it is closed. Nil for an open one, for a
    /// tile without a delegation and before the first read of the receipts (then the TC#46 rule decides alone).
    /// Any open delegation bound to the tile keeps it open, also beside its link: a lead's correction under its
    /// own delegation ID still moves the worker off an exhausted account.
    func limitSwitchClosedDelegation(_ session: WorkspaceSession) -> String? {
        guard let observation = CockpitLeadHandbackObservation.snapshot, !isProjectLeadTile(session.id)
        else { return nil }
        let known = [observation.reportedReceipts, observation.receipts].joined()
        let id = session.id.rawValue.uuidString
        let own = known.filter { $0.sessionID?.caseInsensitiveCompare(id) == .orderedSame }
        guard !own.contains(where: { !CockpitLimitSwitch.isClosed($0) }) else { return nil }
        if let link = CockpitWorkerLinks.shared.links[session.id] {
            return known.contains { $0.id == link.delegationID && CockpitLimitSwitch.isClosed($0) }
                ? link.delegationID : nil
        }
        // A tile without a link (an external agent's or a board start's): its own closed delegation.
        return own.first?.id
    }

    /// True for a tile whose delegation is closed; the log names the skip once per tile.
    func limitSwitchSkipsClosedDelegation(_ session: WorkspaceSession) -> Bool {
        guard let delegation = limitSwitchClosedDelegation(session) else { return false }
        if CockpitLimitSwitch.leftFinished.insert(session.id).inserted {
            let line = "limit switch \(session.id.rawValue.uuidString) skipped: delegation \(delegation) is closed"
            CockpitOrchestrationLog.logger.notice("\(line, privacy: .public)")
        }
        return true
    }
}

extension CockpitLimitSwitch {
    /// Closed: reported (an "abbruch" too), ended, failed to start, declined, or closed by its lead. A lead's
    /// closure holds only until the receipt changes again (`stallReason`), e.g. because its worker went on.
    nonisolated static func isClosed(_ receipt: ExternalDelegationReceipt) -> Bool {
        switch receipt.state {
        case .reported, .ended, .failedStart, .declined: true
        case .received, .approved, .started, .unknown, .forwarded:
            receipt.stallClosedAt.map { $0 >= receipt.updatedAt } ?? false
        }
    }
}
