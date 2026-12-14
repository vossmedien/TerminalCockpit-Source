import CoreDomain
import Foundation
import PersistenceAPI

extension CockpitRootView {
    /// The role a restored tile runs as. A bound project lead sleeps like any tile and is woken by its
    /// worker's report; the orchestrator's own coordinator session is never a delegated worker either.
    func restoreSpendingSubject(_ session: WorkspaceSession) -> SpendingSubject {
        guard let settings = orchestration?.state.settings else { return .worker }
        return Self.spendingSubject(
            sessionID: session.id, threadID: session.threadID,
            leadSessionIDs: Set((settings.projectLeads ?? []).map(\.sessionID)),
            provisioningSessionIDs: Set((settings.projectLeadAssignments ?? []).map(\.provisioningSessionID)),
            orchestratorThreadID: settings.orchestratorThreadID,
        )
    }

    /// The role of a tile as a pure rule, so the wake-up path is testable without a running view.
    static func spendingSubject(
        sessionID: SessionID, threadID: String?,
        leadSessionIDs: Set<SessionID>, provisioningSessionIDs: Set<SessionID>, orchestratorThreadID: String?,
    ) -> SpendingSubject {
        if leadSessionIDs.contains(sessionID) || provisioningSessionIDs.contains(sessionID) {
            return .lead
        }
        if let threadID, threadID == orchestratorThreadID {
            return .orchestrator
        }
        return .worker
    }

    /// The saving mode's effect check for a start outside the plan (ADR 0057 point 4): a reopen, a
    /// goal resume and a restore launch a process with the tile's own model, account and project.
    /// A refusal shows on the tile instead of starting.
    func restorePassesSavingMode(
        _ session: WorkspaceSession, focusAfterRestore: Bool, recordsManualOpen: Bool = true,
    ) async -> Bool {
        do {
            // An automatic restore continues an already reserved run; it never consumes a free
            // one-off approval for another run or project (review 6, point 6). A bound lead and the
            // orchestrator itself are no delegated workers: the cost profile never blocks their wake-up
            // (review 7, blocker 2); the data rule still applies.
            try await requireSessionStartSpendingAllowed(
                session, reason: "restore", allowsEscalation: false, subject: restoreSpendingSubject(session),
            )
            return true
        } catch {
            await handleRestorationOutcome(
                .failed(WorkspaceRestorationFailure(message: error.localizedDescription, recovery: .none)),
                for: session, focusAfterRestore: focusAfterRestore, recordsManualOpen: recordsManualOpen,
            )
            return false
        }
    }
}
