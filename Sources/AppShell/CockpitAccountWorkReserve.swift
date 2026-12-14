import AccountFeature
import ClaudeCLIAdapter
import CoreDomain
import Foundation
import Observation
import OrchestrationFeature
import SessionFeature
import UsageFeature

/// Shared by terminal input and the native command path, independent of orchestration being on.
@MainActor
@Observable
final class CockpitAccountWorkReserve {
    static let shared = CockpitAccountWorkReserve()
    var blocked: [AccountID: String] = [:]
    var reserves: [AccountID: OrchestrationAccountReserve] = [:]
    var inputFeedback: [SessionID: String] = [:]
    var protecting = Set<SessionID>()
    /// Sessions whose goal the reserve paused, not the user: the limit switch may still move them.
    var pausedAtReserve = Set<SessionID>()
    var synchronizationGeneration: UInt64 = 0
    /// False from the primary window's launch until this run has read usage once and synchronized the
    /// reserves (AC-S1). Before that `blocked` is empty and an exhausted account looks free: no automatic
    /// start, wake or limit switch decides on it. True outside a launch (tests, secondary windows).
    var usageSettled = true
    /// A worker reserves synchronously before the first suspending launch step.
    var automaticStarts: [SessionID: AccountID] = [:]
    /// Unconfirmed reserve pauses (TC#47): failures so far and when the next try may run.
    var pauseRetries: [SessionID: (failures: Int, notBefore: Date)] = [:]

    /// The wait after the `failures`-th unconfirmed pause: doubling from one minute up to 30 minutes,
    /// instead of a Ctrl-C every pass (TC#47: every 33 s for hours).
    nonisolated static func pauseRetryDelay(failures: Int) -> TimeInterval {
        failures > 0 ? min(30 * 60, 60 * pow(2, Double(min(failures - 1, 16)))) : 0
    }

    func pauseRetryDue(_ id: SessionID, now: Date = Date()) -> Bool {
        pauseRetries[id].map { now >= $0.notBefore } ?? true
    }

    /// True only on the change into the unconfirmed state, so the log names it once.
    func recordPauseFailure(_ id: SessionID, now: Date = Date()) -> Bool {
        let failures = (pauseRetries[id]?.failures ?? 0) + 1
        pauseRetries[id] = (failures, now.addingTimeInterval(Self.pauseRetryDelay(failures: failures)))
        return failures == 1
    }

    func requireWork(_ accountID: AccountID) throws {
        _ = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        guard blocked[accountID] == nil else { throw SessionCommandError.workReserveReached }
    }

    static func remaining(_ state: AccountUsageState?) -> Double? {
        let now = Date()
        guard case let .fresh(snapshot)? = state, snapshot.isFresh(at: now), snapshot.fetchedAt <= now else {
            return nil
        }
        return snapshot.remainingPercent(at: now)
    }

    static func creditsAvailable(_ state: AccountUsageState?) -> Bool {
        guard case let .fresh(snapshot)? = state, snapshot.isFresh(), snapshot.fetchedAt <= Date() else { return false }
        return snapshot.codexCredits?.permitsWork == true && snapshot.spendControlReached != true
    }

    /// The periodic pass pauses only a tile whose runtime runs (TC#94): a stopped tile has no turn to
    /// interrupt, so its pause could never be confirmed and was retried with a Ctrl-C every 30 s. The
    /// input block (`setWorkRestrictedAccounts`) still holds for it, a restore protects before it starts
    /// (`CockpitRestoreActions`), and once it runs again the next pass pauses it. TC#47: a tile that may
    /// be working is protected every pass; an idle one waits for its retry, and one the reserve paused is done.
    nonisolated static func pausesInPass(
        runtimeRunning: Bool, blocked: Bool, protectionRequired: Bool,
        pausedAtReserve: Bool = false, working: Bool = true, retryDue: Bool = true,
    ) -> Bool {
        runtimeRunning && blocked && protectionRequired && (working || (!pausedAtReserve && retryDue))
    }

    static func requiresWorkProtection(_ state: AccountUsageState?, reserve: OrchestrationAccountReserve) -> Bool {
        guard case let .fresh(snapshot)? = state, let remaining = remaining(state) else { return false }
        return OrchestrationQuotaSnapshot(
            remainingPercent: remaining, resetsAt: nil, fetchedAt: snapshot.fetchedAt, staleAt: snapshot.staleAt,
            codexCredits: snapshot.codexCredits, spendControlReached: snapshot.spendControlReached,
        ).requiresWorkProtection(reserve)
    }
}

extension CockpitRootView {
    /// The minimum rest an automatically chosen account needs for a worker of the class.
    func classAdmissionMinimum(_ taskClass: DelegationTaskClass?) -> Int {
        AutomaticWorkAdmission.minimum(
            for: taskClass, general: (orchestration?.state.settings ?? .init()).automaticWorkMinimum,
        )
    }

    /// `minimum` nil: the user's general minimum. An account without credit takes no new work, also when
    /// named, until a turn there works again (`accountOutOfCredit`, TC#70). `excluding` named the session
    /// that did not count towards the session limit; no number of sessions decides any more (17.11.2026).
    func automaticAccountWorkRefusal(
        _ account: AccountID, excluding _: SessionID? = nil, minimum: Int? = nil,
    ) -> String? {
        if let credit = accountOutOfCredit(account) {
            return credit
        }
        let settings = orchestration?.state.settings ?? .init()
        let claude = ClaudeAccountsController.shared.account(account)
        let requiresQuota = accountBilling(account) == .subscription
        let claudeUsage = CockpitUsageBridge.shared.claude[account.rawValue.uuidString]
        let freshClaude = claudeUsage
            .flatMap { (0 ... 300).contains(Date().timeIntervalSince($0.capturedAt)) ? $0 : nil }
        let usageState = usageController.state(for: account)
        let remaining = claude != nil ? CockpitQuota.claudeAutomaticRemaining(freshClaude, now: Date())
            : AntigravitySessionSupport.nonClaudeRemaining(account, usage: usageState)
        let spendControlReached = usageState?.snapshot.map {
            $0.isFresh() && $0.fetchedAt <= Date() && $0.spendControlReached == true
        } ?? false
        return AutomaticWorkAdmission.refusal(
            remaining: remaining, requiresQuota: requiresQuota, minimum: minimum ?? settings.automaticWorkMinimum,
            creditsAvailable: claude == nil && CockpitAccountWorkReserve
                .creditsAvailable(usageController.state(for: account)),
            spendControlReached: claude == nil && spendControlReached,
        )
    }

    func requireAutomaticAccountWork(_ account: AccountID, excluding sessionID: SessionID? = nil) throws {
        try CockpitAccountWorkReserve.shared.requireWork(account)
        if let reason = automaticAccountWorkRefusal(account, excluding: sessionID) {
            throw WorkerUnavailable(reason: reason)
        }
    }

    /// One-time adoption of the former orchestrator-only settings. Explicit account values win.
    func migrateAccountWorkReserves() async {
        for legacy in orchestration?.state.settings.accountReserves ?? [] {
            guard legacy.remainingPercent > 0 else { continue }
            guard accountController.accounts.contains(where: {
                $0.id == legacy.accountID && $0.workReservePercent == nil
            }) else { continue }
            _ = await accountController.setWorkReserve(id: legacy.accountID, remainingPercent: legacy.remainingPercent)
        }
        await synchronizeAccountWorkReserves()
    }

    func synchronizeAccountWorkReserves() async {
        guard isPrimaryWindow else { return }
        let state = CockpitAccountWorkReserve.shared
        state.synchronizationGeneration &+= 1
        let generation = state.synchronizationGeneration
        let accounts = accountController.accounts
        let global = CockpitAccountExhaustionFallbackPolicy.load(key: CockpitAccountExhaustionFallbackPolicy.globalKey)
        let reserves = Self.accountWorkReserves(accounts, global: global)
        await orchestration?.setAccountWorkReserves(reserves)
        guard isPrimaryWindow, generation == state.synchronizationGeneration,
              accounts == accountController.accounts,
              global == CockpitAccountExhaustionFallbackPolicy
              .load(key: CockpitAccountExhaustionFallbackPolicy.globalKey)
        else { return }
        var blocked: [AccountID: String] = [:]
        for reserve in reserves {
            if reserve.allowsExistingCredits == true,
               CockpitAccountWorkReserve.creditsAvailable(usageController.state(for: reserve.accountID)) {
                continue
            }
            let remaining = CockpitAccountWorkReserve.remaining(usageController.state(for: reserve.accountID))
            if remaining.map({ $0 <= Double(reserve.remainingPercent) }) ?? true {
                let confirmed = CockpitAccountWorkReserve.requiresWorkProtection(
                    usageController.state(for: reserve.accountID), reserve: reserve,
                )
                blocked[reserve.accountID] = workReserveNotice(reserve, confirmed: confirmed)
            }
        }
        blocked.merge(claudeReserveNotices()) { profile, _ in profile }
        CockpitAccountWorkReserve.shared
            .reserves = Dictionary(uniqueKeysWithValues: reserves.map { ($0.accountID, $0) })
        CockpitAccountWorkReserve.shared.blocked = blocked
        await sessionCommands?.setWorkRestrictedAccounts(Set(blocked.keys))
    }

    /// With no explicit reserve, native credits are usable without enabling account failover. A positive
    /// reserve remains binding unless the existing policy explicitly allows credits. An account billed per use
    /// has no quota to hold, whatever percent is set: its reading never arrives, so an entry would hold it
    /// "Nutzung wird geprüft" for good while `groupIsExhausted` still counts it as able to take the work.
    nonisolated static func accountWorkReserves(
        _ accounts: [ManagedAccountProfile], global: CockpitAccountExhaustionFallbackPolicy?,
    ) -> [OrchestrationAccountReserve] {
        accounts.compactMap { profile -> OrchestrationAccountReserve? in
            let billing = CockpitAccountBilling.of(profile)
            guard billing != .perUse else { return nil }
            let threshold = global?.sourceAccountID == profile.id ? global?.sourceRemainingPercent : nil
            let creditAuthorized = (global?.targetAccountID == profile.id && global?.allowsExistingCredits == true)
                || (billing == .subscription && (threshold ?? profile.workReservePercent ?? 0) == 0)
            guard let remaining = threshold ?? profile.workReservePercent ?? (creditAuthorized ? 0 : nil)
            else { return nil }
            return .init(accountID: profile.id, remainingPercent: remaining, allowsExistingCredits: creditAuthorized)
        }
    }

    /// Claude's own reserve holds like every other provider's (release owner 26.10.2026: a named Claude
    /// account started below it, the map held managed profiles only). OpenCode has no quota and no entry.
    private func claudeReserveNotices() -> [AccountID: String] {
        let held = Self.claudeReservesHeld(
            ClaudeAccountsController.shared.accounts, usage: CockpitUsageBridge.shared.claude,
            models: { Self.candidateModels(modelCatalogController.state(for: $0)).map(\.id) }, now: Date(),
        )
        return Dictionary(uniqueKeysWithValues: held.map { id, reserve in
            (id, workReserveNotice(.init(accountID: id, remainingPercent: reserve), confirmed: true))
        })
    }

    /// Subscription accounts whose reserve holds, with that reserve: only a confirmed reading on every offered
    /// model holds (`claudeReserveHolds`); missing usage holds nothing, so no tile's input is blocked blind.
    nonisolated static func claudeReservesHeld(
        _ accounts: [ClaudeAccount], usage: [String: ClaudeUsageSnapshot], models: (AccountID) -> [String], now: Date,
    ) -> [AccountID: Int] {
        accounts.reduce(into: [:]) { held, account in
            guard !account.isAPI, let reserve = account.workReservePercent, reserve > 0, claudeReserveHolds(
                usage[account.id.rawValue.uuidString], reservePercent: reserve, models: models(account.id), now: now,
            ) else { return }
            held[account.id] = reserve
        }
    }

    private func workReserveNotice(_ reserve: OrchestrationAccountReserve, confirmed: Bool) -> String {
        guard confirmed else {
            return String(
                localized: "Accountreserve: Nutzung wird geprüft. Steuerung und Accountwechsel bleiben verfügbar.",
                bundle: .main,
            )
        }
        return String(
            localized: "Accountreserve von \(reserve.remainingPercent) % erreicht. Neue Arbeitsaufträge sind gesperrt.",
            bundle: .main,
        )
    }

    /// Only a fresh confirmed threshold interrupts running work; missing usage blocks new input.
    func protectSessionsAtWorkReserve() async {
        await orchestration?.protectAccountProjectWork()
        let state = CockpitAccountWorkReserve.shared
        state.pauseRetries = state.pauseRetries.filter { id, _ in
            workspaceSessions.first { $0.id == id }.map { state.blocked[$0.accountID] != nil } ?? false
        }
        for session in workspaceTiles.visibleSessions(in: workspaceSessions) where !session.isClaudeSession {
            let pausedAtReserve = state.pausedAtReserve.contains(session.id)
            guard !Task.isCancelled,
                  let reserve = state.reserves[session.accountID],
                  CockpitAccountWorkReserve.pausesInPass(
                      runtimeRunning: runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true,
                      blocked: state.blocked[session.accountID] != nil,
                      protectionRequired: CockpitAccountWorkReserve.requiresWorkProtection(
                          usageController.state(for: session.accountID), reserve: reserve,
                      ),
                      pausedAtReserve: pausedAtReserve,
                      working: sessionStatus(for: session).mayBeBusy,
                      retryDue: state.pauseRetryDue(session.id),
                  )
            else { continue }
            await protectSessionAtWorkReserve(session)
        }
    }

    func protectSessionAtWorkReserve(_ session: WorkspaceSession) async {
        guard CockpitAccountWorkReserve.shared.blocked[session.accountID] != nil,
              let reserve = CockpitAccountWorkReserve.shared.reserves[session.accountID],
              CockpitAccountWorkReserve.requiresWorkProtection(
                  usageController.state(for: session.accountID), reserve: reserve,
              ), let threadID = session.threadID, let sessionCommands,
              CockpitAccountWorkReserve.shared.protecting.insert(session.id).inserted else { return }
        defer { CockpitAccountWorkReserve.shared.protecting.remove(session.id) }
        let (usage, accountID) = (usageController, session.accountID)
        let stillProtecting: @Sendable () async throws -> Void = {
            try await MainActor.run {
                guard !Task.isCancelled, CockpitAccountWorkReserve.shared.reserves[accountID] == reserve,
                      CockpitAccountWorkReserve.shared.blocked[accountID] != nil,
                      CockpitAccountWorkReserve.requiresWorkProtection(usage.state(for: accountID), reserve: reserve)
                else { throw CancellationError() }
            }
        }
        do {
            let pausedGoal = try await sessionCommands
                .pauseForWorkReserve(accountID: accountID, threadID: threadID, authorize: stillProtecting)
            // Only a goal this protection paused itself marks the tile; a user-paused one stays the user's.
            if pausedGoal {
                CockpitAccountWorkReserve.shared.pausedAtReserve.insert(session.id)
            }
            CockpitAccountWorkReserve.shared.pauseRetries[session.id] = nil
        } catch {
            guard CockpitAccountWorkReserve.shared.reserves[session.accountID] == reserve,
                  CockpitAccountWorkReserve.requiresWorkProtection(
                      usageController.state(for: session.accountID), reserve: reserve,
                  ) else { return }
            // A TUI connected to its own native server may own the active turn: the shared way
            // interrupts it on that backend, or presses the marked Ctrl-C fallback (TC#268 P4).
            _ = try? await interruptRunningTurn(session, authorize: stillProtecting)
            // One line per change into this state; the retries back off silently (TC#47).
            guard CockpitAccountWorkReserve.shared.recordPauseFailure(session.id) else { return }
            CockpitOrchestrationLog.logger.error("Accountreserve: Pause nicht bestätigt: \(error.localizedDescription)")
        }
    }
}
