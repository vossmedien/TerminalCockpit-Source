import CockpitInboxFeature
import CoreDomain
import Foundation

/// The lead's acceptance of a successful text report, carried from the delegation receipt to the worker link.
extension CockpitReleasedWorkers {
    /// Delegations whose receipt decision was read this app run (a few bytes each, until quit).
    @MainActor static var acceptanceRead: Set<String> = []
    /// When the lead accepted a text worker in this app run: a follow-up note sent right after the
    /// decision reaches the still running CLI before the release stops it.
    @MainActor static var acceptedAt: [SessionID: Date] = [:]
    static let acceptanceSettle: TimeInterval = 2 * 60

    /// The acceptance still settling, or nil.
    static func acceptanceHold(acceptedAt: Date?, now: Date) -> String? {
        guard let acceptedAt, now.timeIntervalSince(acceptedAt) < acceptanceSettle else { return nil }
        return "Abnahme jünger als 2 Minuten; Folgenotiz des Leads möglich"
    }

    /// The receipt's recorded lead acceptance of a successful report, which the link may not carry yet.
    /// Only a text worker: a Codex worker's handback acceptance still waits for its own integration.
    static func adoptsAcceptance(_ link: WorkerLink, leadDecision: String?) -> Bool {
        link.reportsAsText && link.reported && link.outcome == .success && link.accepted != true
            && leadDecision == LeadHandbackDecision.Outcome.accepted.rawValue
    }
}

extension CockpitRootView {
    /// A lead acceptance recorded on the receipt before `markTextOnlyAcceptance` existed reaches the link here,
    /// once per delegation and app run; later decisions mark the link themselves. Only tiles of this window
    /// with a reported, successful, unaccepted link are read, off the main actor.
    func adoptRecordedAcceptances() async {
        let pending = workspaceSessions.filter { session in
            guard let link = CockpitWorkerLinks.shared.links[session.id], link.reportsAsText, link.reported,
                  link.outcome == .success, link.accepted != true else { return false }
            return !CockpitReleasedWorkers.acceptanceRead.contains(link.delegationID)
        }
        guard !pending.isEmpty else { return }
        let read = Dictionary(uniqueKeysWithValues: pending.compactMap { session in
            CockpitWorkerLinks.shared.links[session.id].map { (session.id, $0.delegationID) }
        })
        let decisions = await releasedLeadDecisions(pending)
        for session in pending {
            // A follow-up delegation into the same tile during the read is not this decision's.
            guard let link = CockpitWorkerLinks.shared.links[session.id], link.delegationID == read[session.id]
            else { continue }
            CockpitReleasedWorkers.acceptanceRead.insert(link.delegationID)
            if CockpitReleasedWorkers.adoptsAcceptance(link, leadDecision: decisions[session.id]) {
                CockpitWorkerLinks.shared.markAccepted(session.id)
                CockpitOrchestrationLog.logger.notice("""
                released worker \(session.id.rawValue.uuidString, privacy: .public) accepted from receipt \
                (delegation \(link.delegationID, privacy: .public))
                """)
            }
        }
    }

    /// A fresh acceptance or a note still on the desk keeps the CLI: a stopped worker is not woken by a
    /// note, so the lead's follow-up would expire undelivered.
    func acceptanceFollowUpHold(_ session: WorkspaceSession) -> String? {
        if let hold = CockpitReleasedWorkers.acceptanceHold(
            acceptedAt: CockpitReleasedWorkers.acceptedAt[session.id], now: Date(),
        ) {
            return hold
        }
        let target = session.id.rawValue.uuidString
        return CockpitSessionInsight.desk.pending.contains { $0.admitted.target.id == target }
            ? "Notiz wartet auf Zustellung" : nil
    }
}
