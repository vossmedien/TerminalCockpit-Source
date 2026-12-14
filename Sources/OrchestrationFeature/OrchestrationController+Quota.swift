import CoreDomain
import Foundation

public extension OrchestrationController {
    /// Account profiles own reserves. Updating them does not cancel a running control request.
    func setAccountWorkReserves(_ reserves: [OrchestrationAccountReserve]) async {
        await bootstrap()
        guard didLoad else { return }
        quotaCoordinator.accountWorkProtectionIsExternal = true
        guard state.settings.accountReserves != reserves else { return }
        state.settings.accountReserves = reserves
        do { try await persist() } catch { fail(error) }
        startQuotaMonitoring()
    }

    /// Called after the account governor has attempted the explicit fallback.
    func protectAccountProjectWork() async {
        for reserve in state.settings.accountReserves ?? [] {
            await checkAndProtectQuota(reserve, force: false, protectWork: true)
        }
    }

    func stopQuotaMonitoring() {
        quotaCoordinator.stopMonitoring()
    }

    /// A coordinator that moved to another account no longer waits for the old one's backoff.
    func clearRateLimit() {
        quotaCoordinator.clearRateLimit()
    }

    func refreshQuota() async {
        for reserve in state.settings.accountReserves ?? [] {
            await checkAndProtectQuota(reserve, force: true)
        }
    }

    /// Recovery is background work. It must never invalidate a direct chat or spend its reserve.
    func automaticResumeAllowed() async -> Bool {
        guard canAutomaticallyResume, let accountID = state.settings.orchestratorAccountID else { return false }
        let expectedGeneration = generation
        let historyAccountID = state.settings.orchestratorHistoryAccountID
        let permitted = await routineQuotaAllows(accountID)
        guard permitted, canAutomaticallyResume, generation == expectedGeneration, !Task.isCancelled,
              state.settings.orchestratorAccountID == accountID,
              state.settings.orchestratorHistoryAccountID == historyAccountID else { return false }
        // Quota alone cannot recover an unavailable account/history binding. Validate the existing
        // profile before clearing the failure notice or scheduling another assessment.
        if !usesClaudeCoordinator {
            do { try await bindCoordinatorHistory(accountID: accountID) }
            catch { return false }
        }
        return canAutomaticallyResume && generation == expectedGeneration && !Task.isCancelled
            && state.settings.orchestratorAccountID == accountID
            && state.settings.orchestratorHistoryAccountID == historyAccountID
    }
}

extension OrchestrationController {
    /// Assessments on a rate-limited coordinator account wait this long; another account does not.
    nonisolated static var rateLimitBackoff: TimeInterval {
        OrchestrationQuotaCoordinator.rateLimitBackoff
    }

    nonisolated static func rateLimitBackoffHolds(
        _ limited: OrchestrationRateLimit?, accountID: AccountID, claude: Bool, now: Date,
    ) -> Bool {
        OrchestrationQuotaCoordinator.rateLimitBackoffHolds(limited, accountID: accountID, claude: claude, now: now)
    }

    private var canAutomaticallyResume: Bool {
        workAllowed() && isPaused && state.settings.enabled && !isEvaluating && !chatQueue.hasActiveWork
            && !isTransferringCoordinator
    }

    func startQuotaMonitoring() {
        let reserves = state.settings.accountReserves ?? []
        clearQuotaProtectionNoticeIfResolved()
        quotaCoordinator.startMonitoring(reserves: reserves, workAllowed: workAllowed()) { [weak self] reserve in
            await self?.checkAndProtectQuota(reserve, force: true)
        }
    }

    func quotaAllows(_ accountID: AccountID) async -> Bool {
        await quotaCoordinator.quotaAllows(accountID) { [weak self] in
            self?.state.settings.accountReserves
        }
    }

    /// A local coordinator does not spend a Codex account's quota on assessments. OpenCode is local
    /// too: its Go plan has its own limit and no Codex account of its own.
    var usesClaudeCoordinator: Bool {
        switch state.settings.modelStrategy.selection?.effectiveProvider {
        case .claudeCode, .openCode: true
        default: false
        }
    }

    func coordinatorQuotaAllows(_ accountID: AccountID) async -> Bool {
        await quotaCoordinator.coordinatorQuotaAllows(
            accountID,
            usesClaudeCoordinator: usesClaudeCoordinator,
        ) { [weak self] in
            self?.state.settings.accountReserves
        }
    }

    func routineQuotaAllows(_ accountID: AccountID) async -> Bool {
        await quotaCoordinator.routineQuotaAllows(
            accountID,
            usesClaudeCoordinator: usesClaudeCoordinator,
        ) { [weak self] in
            self?.state.settings.accountReserves
        }
    }

    func requireControlQuotaAvailable(_ accountID: AccountID) throws {
        try quotaCoordinator.requireControlQuotaAvailable(accountID, reserves: state.settings.accountReserves)
    }

    func authorizeEvaluation(accountID: AccountID, generation expected: Int) async throws {
        let permitted = await routineQuotaAllows(accountID)
        guard workAllowed(), generation == expected, !isPaused, !Task.isCancelled,
              state.settings.enabled, state.settings.orchestratorAccountID == accountID
        else { throw OrchestrationError.permissionChanged }
        guard permitted else { throw OrchestrationError.quotaRestricted }
    }

    func requireQuotaAvailable(_ accountID: AccountID) throws {
        try quotaCoordinator.requireQuotaAvailable(accountID, reserves: state.settings.accountReserves)
    }

    private func checkAndProtectQuota(
        _ reserve: OrchestrationAccountReserve, force: Bool, protectWork: Bool = false,
    ) async {
        await quotaCoordinator.checkAndProtectQuota(
            reserve,
            force: force,
            protectWork: protectWork,
            currentReserves: { [weak self] in self?.state.settings.accountReserves },
            onPermits: { [weak self] accountID in
                guard let self else { return }
                clearQuotaProtectionNoticeIfResolved()
                await resumeQuotaPausedGoals(accountID: accountID)
            },
            onDenied: { [weak self] reserve, status in
                await self?.handleQuotaDenied(reserve: reserve, status: status)
            },
        )
    }

    private func handleQuotaDenied(reserve: OrchestrationAccountReserve, status: OrchestrationQuotaStatus) async {
        if reserveAffectsWork(reserve.accountID) {
            notice = quotaProtectionNotice
        } else {
            clearQuotaProtectionNoticeIfResolved()
        }
        // Missing or stale usage only holds back automatic work; pausing running goals needs a
        // confirmed reading at or below the reserve.
        guard case let .available(snapshot) = status, snapshot.requiresWorkProtection(reserve) else { return }
        let selected = state.settings.selectedSessions.filter { $0.accountID == reserve.accountID }
        for identity in selected {
            guard !Task.isCancelled, state.settings.accountReserves?.contains(reserve) == true else { return }
            guard let context = contexts[identity] else { continue }
            await protectGoalForQuota(context, reserve: reserve)
        }
    }

    private var quotaProtectionNotice: String {
        String(
            localized: """
            Kontingent am Limit oder an der Reserve: Automatische Arbeit ist gesperrt. \
            Laufende Goals pausieren nur bei bestätigter Reserve.
            """,
            bundle: .main,
        )
    }

    private func clearQuotaProtectionNoticeIfResolved() {
        guard notice == quotaProtectionNotice,
              (state.settings.accountReserves ?? []).allSatisfy({ reserve in
                  !reserveAffectsWork(reserve.accountID) || quotaStatuses[reserve.accountID]?.permits(reserve) == true
              }) else { return }
        notice = nil
    }

    /// An exhausted account matters only while a selected session or the coordinator itself uses it.
    func reserveAffectsWork(_ accountID: AccountID) -> Bool {
        state.settings.selectedSessions.contains { $0.accountID == accountID }
            || (!usesClaudeCoordinator && state.settings.orchestratorAccountID == accountID)
    }

    func requireQuotaPermission(_ context: OrchestrationSessionContext, reserve: OrchestrationAccountReserve) throws {
        guard !Task.isCancelled, state.settings.accountReserves?.contains(reserve) == true,
              state.settings.selectedSessions.contains(context.identity), contexts[context.identity] == context,
              case let .available(snapshot)? = quotaStatuses[reserve.accountID],
              snapshot.requiresWorkProtection(reserve) else {
            throw OrchestrationError.permissionChanged
        }
    }
}
