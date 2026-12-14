import CoreDomain
import Foundation
import SessionFeature

enum CockpitSleepWakeTrigger: String {
    case delivery
    case schedule
}

extension CockpitRootView {
    /// A queued delivery or a due schedule wakes a sleeping original through the explicit resume path.
    /// The input itself stays queued and its own transport types it once the session runs. A stranded
    /// sleep (original CLI ended, backend outcome open) wakes the same way: the restore path decides
    /// its backend, as for a Goal or reopen (ADR 0042), instead of leaving the input waiting for good.
    @discardableResult
    func wakeSleepingSession(_ id: SessionID, trigger: CockpitSleepWakeTrigger) -> Bool {
        startSleepWake(id, trigger: trigger) != nil
    }

    /// The resume task of a granted wake, for a caller that delivers right after it.
    func startSleepWake(_ id: SessionID, trigger: CockpitSleepWakeTrigger) -> Task<Void, Never>? {
        let resources = CockpitResourceComposition.shared
        guard !isReportedBoardIntake(id),
              let session = workspaceSessions.first(where: { $0.id == id }) else { return nil }
        // On an exhausted account the wake switches first; that account's reserve then holds nothing.
        let switches = sleepWakeNeedsAccountSwitch(session)
        guard Self.permitsSleepWake(
            resources.sleeps[id], unreadable: resources.unreadableSleepIDs.contains(id),
            running: runtimeStore.runtime(for: id)?.lifecycle.isRunning == true,
            stopped: scopeStopped(session) || CockpitGlobalStopPolicy.shared.isStopped,
            needsReview: requiresImportedSessionReview(session), primary: isPrimaryWindow,
            held: sleepWakeHeld(session, switchesAccount: switches),
        ), CockpitSleepWakeThrottle.claim(id) else { return nil }
        return Task {
            guard !isReportedBoardIntake(id) else { return }
            var target = session
            if CockpitSleepRebind.pending()[id.rawValue.uuidString] != nil {
                // A crash between switch and rebind: finish it before anything resumes.
                _ = await finishSleepRebind(session)
            } else if switches, await switchSleepingSessionForQuota(session),
                      let switched = workspaceSessions.first(where: { $0.id == id }) {
                target = switched
            }
            // Without a switch the blocked account's reserve still holds the wake.
            guard target.accountID != session.accountID
                || CockpitAccountWorkReserve.shared.blocked[session.accountID] == nil else { return }
            do {
                try await resumeResourceSession(target, focusAfterRestore: false) {
                    if isReportedBoardIntake(id) {
                        throw CancellationError()
                    }
                }
                // A Goal held at the old account's limit carries on at the new one.
                if target.accountID != session.accountID, !isReportedBoardIntake(id) {
                    _ = await resumeUsageLimitedGoal(id)
                }
            } catch { CockpitResourceSleepLog.failure(id, stage: "wake-\(trigger.rawValue)", error) }
        }
    }

    static func permitsSleepWake(
        _ record: SessionSleepRecord?, unreadable: Bool, running: Bool, stopped: Bool, needsReview: Bool,
        primary: Bool, held: Bool = false,
    ) -> Bool {
        guard let record, record.isResumable else { return false }
        return primary && !unreadable && !running && !stopped && !needsReview && !held
    }

    /// Conditions the resume validation would refuse anyway, or another restore of the same tile:
    /// waking then would only repeat a failing attempt or race that restore into an unconfirmed resume.
    private func sleepWakeHeld(_ session: WorkspaceSession, switchesAccount: Bool) -> Bool {
        // A restored sleeping tile stays `.pending` until resumed, so only a restore in flight holds the wake.
        CockpitTypingLock.isHeld(session.id) || CockpitRestoreInFlight.sessions.contains(session.id)
            || unsentMessageHold(session.id) != nil
            || CockpitChatDraftStore.hasDraft(session: session.id, account: session.accountID)
            || (isProjectLeadTile(session.id) && accountBillsPerUse(session.accountID))
            || (!switchesAccount && CockpitAccountWorkReserve.shared.blocked[session.accountID] != nil)
            // Before the first reading neither the switch decision nor the reserve is known (AC-S1).
            || !CockpitAccountWorkReserve.shared.usageSettled
    }
}
