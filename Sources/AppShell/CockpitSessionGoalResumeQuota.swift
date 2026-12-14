import CodexAPI
import CoreDomain
import Foundation
import OrchestrationFeature

/// An operation-local proof from the existing reader and shared reserve, never a quota cache.
@MainActor
struct SessionGoalResumeQuota {
    private let accountID: AccountID
    private let source: UsageOverviewController
    private let workReserve: CockpitAccountWorkReserve
    private let reserve: OrchestrationAccountReserve
    private let generation: UInt64
    private let snapshot: OrchestrationQuotaSnapshot

    static func read(
        accountID: AccountID, source: UsageOverviewController,
        workReserve: CockpitAccountWorkReserve = .shared,
        current: @escaping @MainActor @Sendable () -> Bool,
    ) async -> Self? {
        guard current(), let reader = source.nativeQuotaReader,
              let reserve = workReserve.reserves[accountID], reserve.accountID == accountID else { return nil }
        let generation = workReserve.synchronizationGeneration
        let status = await reader.quotaStatus(accountID: accountID, force: true)
        guard current(), case let .available(snapshot) = status else { return nil }
        let proof = Self(
            accountID: accountID, source: source, workReserve: workReserve,
            reserve: reserve, generation: generation, snapshot: snapshot,
        )
        return proof.isCurrent(source: source) ? proof : nil
    }

    static func reserveBinding(
        accountID: AccountID, controller: OrchestrationController?,
        workReserve: CockpitAccountWorkReserve = .shared,
    ) -> @MainActor @Sendable () -> Bool {
        let reserve = workReserve.reserves[accountID]
        let generation = workReserve.synchronizationGeneration
        return {
            guard let reserve, reserve.accountID == accountID,
                  generation == workReserve.synchronizationGeneration,
                  workReserve.reserves[accountID] == reserve, workReserve.blocked[accountID] == nil
            else { return false }
            return controller == nil || controller?.state.settings.accountReserves?.contains(reserve) == true
        }
    }

    func isCurrent(source: UsageOverviewController) -> Bool {
        !Task.isCancelled && self.source === source
            && workReserve.synchronizationGeneration == generation
            && workReserve.reserves[accountID] == reserve && workReserve.blocked[accountID] == nil
            && snapshot.spendControlReached != true && snapshot.permits(reserve)
    }

    private func reauthorize(current: @escaping @MainActor @Sendable () -> Bool) async -> Bool {
        guard current(), isCurrent(source: source) else { return false }
        let renewed = await Self.read(
            accountID: accountID, source: source, workReserve: workReserve, current: current,
        )
        return renewed != nil && current() && isCurrent(source: source)
    }

    static func authorizer(
        direct: Self?, goal: CodexThreadGoalSnapshot, session: WorkspaceSession,
        controller: OrchestrationController?, current: @escaping @MainActor @Sendable () -> Bool,
        previous: (@Sendable () async throws -> Void)?,
    ) -> @Sendable () async throws -> Void {
        { @MainActor in
            guard direct.map({ $0.accountID == session.accountID }) ?? true else { throw SessionInputNotWanted() }
            try await previous?()
            guard current() else { throw SessionInputNotWanted() }
            if goal.state == .usageLimited {
                let permitted = if let direct {
                    await direct.reauthorize(current: current)
                } else {
                    await CockpitRootView.quotaPermitsResume(goal, session: session, controller: controller)
                }
                guard permitted, current() else { throw SessionInputNotWanted() }
            }
        }
    }
}
