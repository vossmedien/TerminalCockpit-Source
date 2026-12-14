import CockpitInboxFeature
import CoreDomain
import Foundation

/// Two delegation states nothing moved on (TC#117, 17.11.2026): a `forwarded` request whose lead never took
/// it up (six, the oldest 319 h, behind a lead without credit), and a `started` worker whose tile is visible
/// but held by the Cockpit's own scope stop for days (0c36da57, 63 h). The first expires with its reason, the
/// second ends like a closed tile; it comes back once the stop is lifted or the tile runs.
@MainActor
enum CockpitDelegationStallResolution {
    /// A lead that works answers within a day; one that cannot work for two hours gets two hours.
    nonisolated static let forwardedAge: TimeInterval = 24 * 60 * 60
    nonisolated static let blockedLeadAge: TimeInterval = 2 * 60 * 60
    /// A worker tile the Cockpit's own stop holds this long counts as closed for its delegation.
    nonisolated static let stoppedTileAge: TimeInterval = 2 * 60 * 60
    /// First seen in this run: a stop from before times were kept counts from here, never as old already.
    static var stopFirstSeen: [SessionID: Date] = [:]
    static var leadBlockedSince: [String: Date] = [:]

    nonisolated static func expires(
        _ receipt: ExternalDelegationReceipt, leadBlockedFor: TimeInterval?, now: Date,
    ) -> Bool {
        let age = now.timeIntervalSince(receipt.updatedAt)
        return receipt.state == .forwarded
            && (age >= forwardedAge || age >= blockedLeadAge && (leadBlockedFor ?? 0) >= blockedLeadAge)
    }

    static func expiredReason(leadBlocker: String?) -> String {
        if let leadBlocker {
            return "An den Projekt-Lead weitergeleitet, der nicht arbeiten kann (\(leadBlocker)); nicht übernommen. "
                + "Neu beauftragen oder dem Lead erneut geben, erst den Stand prüfen."
        }
        return "An den Projekt-Lead weitergeleitet, seit über 24 h ohne Rückmeldung zu diesem Auftrag. Hat er die "
            + "Arbeit übernommen, läuft sie unter seiner eigenen Delegation; sonst neu beauftragen."
    }

    nonisolated static func holdsTileClosed(since: Date, now: Date) -> Bool {
        now.timeIntervalSince(since) >= stoppedTileAge
    }
}

extension CockpitRootView {
    /// A visible tile, unless the Cockpit's own stop (control or inactivity) has held it for `stoppedTileAge`:
    /// then it runs nothing and its delegation is as lost as one whose tile closed. The user's STOP, a project
    /// stop and a legacy stop without origin are the user's to lift and end nothing; an unreadable latch proves
    /// nothing. A tile resting without process stays open: the limited-goal resume reopens it at its reset.
    func delegationWorkerTileOpen(_ worker: SessionID, now: Date = Date()) -> Bool {
        typealias Watch = CockpitDelegationStallResolution
        guard workspaceTiles.isVisible(worker) else { return false }
        let latch = CockpitScopeStopLatch.shared
        guard !latch.loadFailed, let session = workspaceSessions.first(where: { $0.id == worker }),
              scopeStopped(session),
              [.control, .inactivity].contains(latch.stopOrigin(session: worker, project: session.projectID))
        else {
            Watch.stopFirstSeen[worker] = nil
            return true
        }
        let since = latch.stoppedSince(session: worker, project: session.projectID)
            ?? Watch.stopFirstSeen[worker] ?? now
        Watch.stopFirstSeen[worker] = Watch.stopFirstSeen[worker] ?? since
        return !Watch.holdsTileClosed(since: since, now: now)
    }

    /// What brings an `ended` receipt back: a running process, or a visible tile no stop holds any more.
    func delegationWorkerRevives(_ worker: SessionID) -> Bool {
        if runtimeStore.runtime(for: worker)?.lifecycle.isRunning == true {
            return true
        }
        guard workspaceTiles.isVisible(worker) else { return false }
        return workspaceSessions.first(where: { $0.id == worker }).map { !scopeStopped($0) } ?? false
    }

    /// Why the project's lead cannot take a forwarded request now, nil while it can.
    func forwardedLeadBlocker(_ receipt: ExternalDelegationReceipt) -> String? {
        let requester = receipt.requesterSessionID.flatMap(UUID.init(uuidString:)).flatMap { id in
            workspaceSessions.first { $0.id.rawValue == id }
        }
        guard let project = requester?.projectID ?? externalReportProject(receipt) else { return nil }
        guard let binding = orchestration?.state.settings.projectLeads?.first(where: { $0.projectID == project }),
              let lead = workspaceSessions.first(where: { $0.id == binding.sessionID }) else {
            return "kein Projekt-Lead mehr gebunden"
        }
        // A stopped lead is the user's or a lead's decision: only the 24 h rule applies to it.
        if scopeStopped(lead) {
            return nil
        }
        // A sleeping lead wakes for the note that carried the request.
        if runtimeStore.runtime(for: lead.id)?.lifecycle.isRunning != true,
           CockpitResourceComposition.shared.sleeps[lead.id] == nil {
            return "Lead läuft nicht"
        }
        if ClaudeActivityMonitor.shared.creditRefused.contains(lead.id) {
            return "Konto des Leads ohne Guthaben"
        }
        return limitSwitchQuotaVerdict(lead.accountID) == .exhausted ? "Kontingent des Leads erschöpft" : nil
    }

    /// Ends each overdue forward once, visible for `endedVisibility` with its reason; its requester hears it
    /// when its tile is still open.
    func expireForwardedDelegations(
        _ receipts: [ExternalDelegationReceipt], in inbox: DelegationInbox, now: Date = Date(),
    ) {
        typealias Watch = CockpitDelegationStallResolution
        let forwarded = receipts.filter { $0.state == .forwarded }
        Watch.leadBlockedSince = Watch.leadBlockedSince.filter { id, _ in forwarded.contains { $0.id == id } }
        for receipt in forwarded {
            let blocker = forwardedLeadBlocker(receipt)
            Watch.leadBlockedSince[receipt.id] = blocker == nil ? nil : Watch.leadBlockedSince[receipt.id] ?? now
            let blockedFor = Watch.leadBlockedSince[receipt.id].map { now.timeIntervalSince($0) }
            guard Watch.expires(receipt, leadBlockedFor: blockedFor, now: now),
                  var ended = inbox.externalReceipt(id: receipt.id), ended.state == .forwarded else { continue }
            let reason = Watch.expiredReason(leadBlocker: (blockedFor ?? 0) >= Watch.blockedLeadAge ? blocker : nil)
            (ended.state, ended.reason, ended.updatedAt) = (.ended, reason, now)
            guard (try? inbox.save(ended)) != nil else { continue }
            CockpitOrchestrationLog.logger.notice("delegation \(receipt.id, privacy: .public) forward expired")
            let requester = receipt.requesterSessionID.flatMap(UUID.init(uuidString:)).flatMap { id in
                workspaceSessions.first { $0.id.rawValue == id && workspaceTiles.isVisible($0.id) }
            }
            if let requester {
                CockpitWorkerLinks.shared.queue(
                    "[Cockpit] Deine Delegation \(receipt.id) ist verfallen: \(reason)", for: requester.id,
                    sender: .cockpit,
                )
            }
        }
    }
}
