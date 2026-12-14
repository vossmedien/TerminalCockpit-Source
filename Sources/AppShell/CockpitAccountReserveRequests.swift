import AccountFeature
import AntigravityAdapter
import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation
import ModelFeature
import OpenCodeAdapter
import ProjectFeature
import SessionInsightFeature
import UsageFeature

/// `cockpit_account_reserve`, taken with the other control requests, and the account rows the
/// helper's `cockpit_accounts` reads from the session snapshot.
extension CockpitRootView {
    /// Returns whether a request was seen (`runRuntimeSwitchRequests`).
    @discardableResult
    func runAccountReserveRequests(_ inbox: DelegationInbox) async -> Bool {
        let requests = await Task.detached(priority: .utility) { inbox.pendingAccountReserveRequests() }.value
        for request in requests where isPrimaryWindow {
            guard await Task.detached(priority: .utility, operation: {
                (try? inbox.claimAccountReserveRequest(request)) == true
            }).value else { continue }
            let (applied, line) = await applyAccountReserve(request)
            let audit = "account reserve \(request.id) by \(request.agent): \(line)"
            CockpitOrchestrationLog.logger.notice("\(audit, privacy: .public)")
            if applied {
                await orchestration?.noteInChat("**Arbeitsreserve per API geändert** · \(line)", visible: true)
            }
            await persistRuntimeControlResult(
                .init(requestID: request.id, applied: applied ? 1 : 0, total: 1, lines: [line]), inbox: inbox,
            )
        }
        return !requests.isEmpty
    }

    /// The settings' own setters; Codex reserves then reach the orchestrator and the tile gates.
    private func applyAccountReserve(_ request: AccountReserveRequest) async -> (Bool, String) {
        let plan: AccountReserveChange.Plan
        switch AccountReserveChange.plan(
            request, externalAllowed: ExternalAgentControlSetting.isOn, candidates: accountReserveCandidates(),
        ) {
        case let .success(value): plan = value
        case let .failure(error): return (false, error.message)
        }
        let line = AccountReserveChange.auditLine(plan, agent: request.agent)
        guard plan.account.current != plan.value else {
            return (true, "\(plan.account.alias): Arbeitsreserve bleibt \(AccountReserveChange.text(plan.value)).")
        }
        if plan.account.isClaude {
            guard ClaudeAccountsController.shared.setWorkReserve(plan.account.id, percent: plan.value) else {
                return (false, "\(plan.account.alias): Arbeitsreserve konnte nicht gespeichert werden.")
            }
            return (true, line)
        }
        guard await accountController.setWorkReserve(id: plan.account.id, remainingPercent: plan.value, authorize: {
            guard ExternalAgentControlSetting.isOn else {
                throw NativeControlError("Die externe Steuerfreigabe wurde entzogen; Arbeitsreserve unverändert.")
            }
        }) else {
            return (false, "\(plan.account.alias): \(accountController.notice ?? "Arbeitsreserve nicht gespeichert.")")
        }
        await synchronizeAccountWorkReserves()
        return (true, line)
    }

    func accountReserveCandidates() -> [AccountReserveCandidate] {
        let codex = accountController.accounts.map {
            AccountReserveCandidate(id: $0.id, alias: $0.alias, isClaude: false, current: $0.workReservePercent)
        }
        return codex + ClaudeAccountsController.shared.accounts.map { account in
            let current = account.workReservePercent.flatMap { $0 > 0 ? $0 : nil }
            return AccountReserveCandidate(id: account.id, alias: account.alias, isClaude: true, current: current)
        }
    }

    /// The binding (lowest applying) window per account, the number the sidebar shows; the published
    /// snapshot carries no credentials.
    func accountInsightEntries(now: Date = Date()) -> [AccountInsightEntry] {
        let blocked = CockpitAccountWorkReserve.shared.blocked
        let codex = accountController.accounts.map { profile in
            AccountInsightEntry(
                id: profile.id.rawValue.uuidString.lowercased(), alias: profile.alias,
                provider: (profile.usageProvider ?? .codex).rawValue, reservePercent: profile.workReservePercent,
                remainingPercent: Self
                    .percent(usageController.state(for: profile.id)?.snapshot?.remainingPercent(at: now)),
                reserveHolds: blocked[profile.id] != nil, unusableReason: accountUnusableReason(profile.id),
            )
        }
        let claude = ClaudeAccountsController.shared.accounts.map { account in
            var entry = Self.claudeInsightEntry(
                id: account.id, alias: account.alias, reserve: account.workReservePercent,
                usage: CockpitUsageBridge.shared.claude[account.id.rawValue.uuidString],
                models: Self.candidateModels(modelCatalogController.state(for: account.id)).map(\.id),
                blocked: blocked[account.id] != nil, now: now,
            )
            entry.unusableReason = accountUnusableReason(account.id)
                ?? ClaudeAccountsController.shared.loginUnusableReason(account.id, now: now)
            return entry
        }
        let openCode = OpenCodeAccountStore.load().map { account in
            AccountInsightEntry(
                id: account.id.rawValue.uuidString.lowercased(), alias: account.alias, provider: "opencode",
                reservePercent: nil,
                remainingPercent: Self
                    .percent(usageController.state(for: account.id)?.snapshot?.remainingPercent(at: now)),
                reserveHolds: blocked[account.id] != nil,
            )
        }
        let antigravity = antigravityInsightEntries(blocked: blocked, now: now)
        return withPlanFacts(codex + claude + openCode + antigravity, now: now)
    }

    private func antigravityInsightEntries(blocked: [AccountID: String], now: Date) -> [AccountInsightEntry] {
        AntigravityAccountsController.shared.accounts.map { account in
            Self.antigravityInsightEntry(
                account: account,
                snapshotRemaining: usageController.state(for: account.id)?.snapshot?.remainingPercent(at: now),
                authState: AntigravityAccountsController.shared.authStates[account.id],
                blocked: blocked[account.id] != nil, unusableReason: accountUnusableReason(account.id),
            )
        }
    }

    nonisolated static func antigravityInsightEntry(
        account: AntigravityAccount, snapshotRemaining: Double?, authState: AntigravityAuthState?,
        blocked: Bool, unusableReason: String?,
    ) -> AccountInsightEntry {
        let reserve = account.workReservePercent.flatMap { $0 > 0 ? $0 : nil }
        let probeRemaining: Double? = if case let .signedIn(report) = authState {
            [report.geminiFiveHour, report.geminiWeekly].compactMap { $0?.remainingPercent }.min()
                ?? report.windows.map(\.remainingPercent).min()
        } else {
            nil
        }
        let remaining = snapshotRemaining ?? probeRemaining
        let reserveHolds = blocked || (reserve.flatMap { threshold in
            remaining.map { $0 <= Double(threshold) }
        } ?? false)
        return AccountInsightEntry(
            id: account.id.rawValue.uuidString.lowercased(), alias: account.alias, provider: "antigravity",
            reservePercent: reserve, remainingPercent: percent(remaining),
            reserveHolds: reserveHolds, unusableReason: unusableReason,
        )
    }

    /// An account is held only when every offered model reaches the reserve. Without a catalog,
    /// only the account-wide windows can establish a hold; unknown usage admits work as at launch.
    nonisolated static func claudeReserveHolds(
        _ usage: ClaudeUsageSnapshot?, reservePercent: Int?, models: [String], now: Date,
    ) -> Bool {
        guard let reservePercent, reservePercent > 0 else { return false }
        return (models.isEmpty ? [""] : models).allSatisfy { model in
            claudeRemaining(usage, model: model, now: now).map { $0 <= Double(reservePercent) } ?? false
        }
    }

    /// One Claude account's row: `remainingPercent` is the account's own number (plan windows); a
    /// model's own week holds only that model and is listed beside it in `modelWindows`.
    nonisolated static func claudeInsightEntry(
        id: AccountID, alias: String, reserve: Int?, usage: ClaudeUsageSnapshot?, models: [String],
        blocked: Bool, now: Date,
    ) -> AccountInsightEntry {
        let reserve = reserve.flatMap { $0 > 0 ? $0 : nil }
        return AccountInsightEntry(
            id: id.rawValue.uuidString.lowercased(), alias: alias, provider: "claude", reservePercent: reserve,
            remainingPercent: percent(CockpitQuota.claudeRemaining(usage, model: "", now: now)),
            reserveHolds: blocked || claudeReserveHolds(usage, reservePercent: reserve, models: models, now: now),
            modelWindows: claudeModelWindows(usage, now: now),
        )
    }

    /// Every model week Claude reported that still applies, by name as Claude prints it; nil when
    /// none does. Beside `remainingPercent`, never folded into it (lead decision TC#54).
    nonisolated static func claudeModelWindows(
        _ usage: ClaudeUsageSnapshot?, now: Date,
    ) -> [AccountModelWindowEntry]? {
        let windows = (usage?.modelWeeks ?? [:]).filter { $0.value.applies(at: now) }
            .sorted { $0.key < $1.key }
            .map { name, week in
                AccountModelWindowEntry(
                    model: name, remainingPercent: UsageQuota.wholePercent(week.remainingPercent),
                    resetsAt: week.resetsAt,
                )
            }
        return windows.isEmpty ? nil : windows
    }

    private nonisolated static func percent(_ remaining: Double?) -> Int? {
        remaining.map(UsageQuota.wholePercent)
    }
}

/// Synthetic native profiles belong to the account projection, not the Codex profile registry.
enum CockpitAccountProjection {
    static func name(for id: AccountID, in names: [AccountID: String]) -> String? {
        if OpenCodeSessionSupport.isOpenCodeAccount(id) {
            return OpenCodeSessionSupport.alias(of: id)
        }
        if AntigravitySessionSupport.isAntigravityAccount(id) {
            return AntigravitySessionSupport.alias(of: id)
        }
        return names[id]
    }
}
