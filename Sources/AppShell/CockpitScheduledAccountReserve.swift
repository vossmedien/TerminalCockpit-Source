import AccountFeature
import AutomationDomain
import CoreDomain
import Foundation

extension CockpitRootView {
    /// Renew the existing async grant before the account manager; SQL validates it at the write.
    func scheduledAccountReserveAuthorization(
        account: ManagedAccountProfile, run: ScheduledRun?, execution: CockpitCompanionExecution?,
        authorizeEffect: (@Sendable () async throws -> Void)?,
    ) async throws -> (schedule: AccountReserveScheduleGrant?, authorize: (@Sendable () throws -> Void)?) {
        guard let run else { return (nil, execution?.authorizeStorage) }
        try CockpitScheduledOrchestratorExecution.requireProject(nil, run: run)
        guard let authorizeEffect, let scheduling = automation?.scheduling, let controller = orchestration else {
            throw NativeControlError("Die ursprüngliche Terminfreigabe für die Accountreserve fehlt.")
        }
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        let live = scheduledAccountReserveLiveAuthorization(account: account, execution: execution)
        let stop = scheduledProjectStorageAuthorization(run, permit: permit)
        let check: @MainActor @Sendable () throws -> Void = {
            try stop()
            try live()
        }
        try await authorizeEffect()
        let grant = try await scheduling.accountReserveExecutionGrant(run)
        try await authorizeEffect()
        guard orchestration === controller else { throw SessionInputNotWanted() }
        return (grant, {
            if Thread.isMainThread {
                try MainActor.assumeIsolated { try check() }
            } else {
                try DispatchQueue.main.sync { try MainActor.assumeIsolated { try check() } }
            }
        })
    }

    private func scheduledAccountReserveLiveAuthorization(
        account: ManagedAccountProfile, execution: CockpitCompanionExecution?,
    ) -> @MainActor @Sendable () throws -> Void {
        let original = orchestration
        let settings = original?.state.settings
        return {
            try Task.checkCancellation()
            try execution?.require()
            guard let original, orchestration === original,
                  original.state.settings.orchestratorAccountID == settings?.orchestratorAccountID,
                  original.state.settings.orchestratorThreadID == settings?.orchestratorThreadID,
                  original.state.settings.modelStrategy.selection == settings?.modelStrategy.selection,
                  accountController.accounts.contains(where: {
                      $0.id == account.id && $0.location == account.location && $0.homeKind == account.homeKind
                          && $0.usageProvider == account.usageProvider
                  }) else { throw SessionInputNotWanted() }
        }
    }
}
