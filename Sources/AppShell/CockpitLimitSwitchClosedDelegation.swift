import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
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
