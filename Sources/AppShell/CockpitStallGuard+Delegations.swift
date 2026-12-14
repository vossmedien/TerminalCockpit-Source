import CockpitInboxFeature
import CoreDomain
import Foundation

/// Delegations nothing moves: a forward whose lead cannot work, a `started` worker without process. The
/// delegation reconciliation keeps expiring and ending them (TC#117); the watchdog only reopens a tile that
/// merely lacks its process, and names the rest.
extension CockpitRootView {
    func stallGuardForwarded(_ receipt: ExternalDelegationReceipt) -> CockpitStallGuard.Delegation? {
        let project = stallGuardProject(receipt)
        if let project, !CockpitScopeStopLatch.shared.loadFailed,
           CockpitScopeStopLatch.shared.isStopped(project: project) {
            return nil
        }
        let blocker = forwardedLeadBlocker(receipt)
        var delegation = CockpitStallGuard.Delegation(
            id: receipt.id, state: .forwarded, label: String(localized: "Delegation \(receipt.id)", bundle: .main),
            projectID: project, lastActivity: receipt.updatedAt, leadBlocker: blocker,
        )
        // Only a lead whose process is missing, on an account that can carry work, is reopened.
        if let project, blocker != nil,
           let binding = orchestration?.state.settings.projectLeads?.first(where: { $0.projectID == project }),
           let lead = workspaceSessions.first(where: { $0.id == binding.sessionID }),
           stallGuardReopenBlocker(lead) == nil {
            delegation.reopenableLead = lead.id
        }
        return delegation
    }

    func stallGuardStarted(_ receipt: ExternalDelegationReceipt) async -> CockpitStallGuard.Delegation? {
        guard let worker = workerID(of: receipt) else { return nil }
        let session = workspaceSessions.first { $0.id == worker }
        let project = session?.projectID ?? stallGuardProject(receipt)
        if let project, !CockpitScopeStopLatch.shared.loadFailed,
           CockpitScopeStopLatch.shared.isStopped(project: project) {
            return nil
        }
        // A goal the user paused, stopped or set to wait is no stall, as for a goal tile (TC#320).
        if let session, scopeStopped(session) || userPausedGoal(session)
            || CockpitClaudeGoalWaits.wait(for: session.id) != nil {
            return nil
        }
        var delegation = CockpitStallGuard.Delegation(
            id: receipt.id, state: .started, label: String(localized: "Delegation \(receipt.id)", bundle: .main),
            projectID: project, lastActivity: receipt.updatedAt,
            worker: worker,
        )
        // A sleeping worker wakes for its next input; it is resting, not lost.
        delegation.workerRunning = runtimeStore.runtime(for: worker)?.lifecycle.isRunning == true
            || CockpitResourceComposition.shared.sleeps[worker] != nil
            || CockpitSessionReopenControl.openingTargets[worker] != nil
        guard let session else {
            delegation.workerBlocker = String(localized: "Die Worker-Kachel gibt es nicht mehr.", bundle: .main)
            return delegation
        }
        delegation.label = "\(session.project) · \(session.session)"
        let activity = await stallGuardLastActivity(session)
        delegation.lastActivity = max(receipt.updatedAt, activity ?? .distantPast)
        delegation.workerBlocker = stallGuardReopenBlocker(session) ?? stallGuardWorkerOwner(session)
        return delegation
    }

    /// Why a tile without process is not simply reopened; nil when it may be.
    func stallGuardReopenBlocker(_ session: WorkspaceSession) -> String? {
        guard workspaceTiles.isVisible(session.id) else {
            return String(localized: "Die Kachel ist geschlossen.", bundle: .main)
        }
        if runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true {
            return String(localized: "Der Prozess läuft.", bundle: .main)
        }
        if scopeStopped(session) {
            return String(localized: "Die Kachel ist gestoppt (Bereichs- oder Nutzerstopp).", bundle: .main)
        }
        if let stopped = CockpitLimitedClaudeGoalResume.userStoppedAt(session.id),
           stopped >= session.lastActivityAt ?? .distantPast {
            return String(localized: "Der Nutzer hat den Prozess beendet.", bundle: .main)
        }
        return stallGuardAccountEmpty(session.accountID, session: session.id)
    }

    /// The same holds as for a goal tile: an unsent text, the typing lock, and a Claude worker the
    /// limited-goal resume takes (TC#117) are not the watchdog's to reopen.
    private func stallGuardWorkerOwner(_ session: WorkspaceSession) -> String? {
        if let owner = stallGuardOwner(session) {
            return owner
        }
        guard session.isClaudeSession, limitedGoalCandidate(session) else { return nil }
        return String(
            localized: "Die Fortsetzung nach dem Kontolimit ist zuständig und hat es noch nicht gelöst.",
            bundle: .main,
        )
    }

    private func stallGuardProject(_ receipt: ExternalDelegationReceipt) -> ProjectID? {
        let requester = receipt.requesterSessionID.flatMap(UUID.init(uuidString:)).flatMap { id in
            workspaceSessions.first { $0.id.rawValue == id }
        }
        return requester?.projectID ?? externalReportProject(receipt)
            ?? receipt.projectID.flatMap(UUID.init(uuidString:)).map(ProjectID.init(rawValue:))
    }
}
