import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation
import ModelFeature
import OrchestrationFeature
import ProjectFeature

/// The coordinator account a quota switch was last tried off, and the accounts that answered 429
/// lately: a new try needs that account to recover, and a limited account is no target meanwhile.
@MainActor
enum CockpitCoordinatorQuotaSwitch {
    static var handled: AccountID?
    /// The reserve-held account whose missing target was already shown; one notice per episode.
    static var heldShown: AccountID?
    /// The actual coordinator account (Claude's for a Claude coordinator) of each 429 seen.
    static var limited: [AccountID: Date] = [:]
    /// A 429 older than this no longer counts as the account's current state.
    nonisolated static let rateLimitFreshness: TimeInterval = 15 * 60

    /// Due after a fresh 429 on this account, at its work reserve, or with a confirmed rest at or below
    /// its switch threshold.
    nonisolated static func isDue(
        limitedAt: Date?, remaining: Double?, threshold: Int, reserveBlocked: Bool = false, now: Date,
    ) -> Bool {
        // An account held at its work reserve stops routine coordinator work: it is due at once (TC#152).
        if reserveBlocked {
            return true
        }
        if let limitedAt, now.timeIntervalSince(limitedAt) < rateLimitFreshness {
            return true
        }
        return remaining.map { $0 <= Double(threshold) } ?? false
    }

    /// Accounts whose 429 is still fresh; they are never a target.
    nonisolated static func cooling(_ limited: [AccountID: Date], now: Date) -> Set<AccountID> {
        Set(limited.filter { now.timeIntervalSince($0.value) < rateLimitFreshness }.keys)
    }

    /// The held coordinator's notice: account, the time it is free again where known, and the user's options.
    nonisolated static func heldBody(alias: String, until: Date?) -> String {
        let free = until.map {
            String(
                localized: "\(alias) ist bis \($0.formatted(date: .abbreviated, time: .shortened)) erschöpft.",
                bundle: .main,
            )
        } ?? String(localized: "\(alias) steht am Limit oder an seiner Reserve.", bundle: .main)
        return free + " " + String(
            localized: """
            Kein anderes Konto mit Kontingent nimmt den Koordinator. \
            Reset abwarten oder den Koordinator per Sammelwechsel auf ein Konto mit Kontingent umstellen.
            """,
            bundle: .main,
        )
    }

    /// The account whose quota the coordinator spends. An OpenCode coordinator runs in the first signed-in
    /// OpenCode account (`OpenCodeCoordinatorProfile`), not in the account its settings keep: judged by
    /// that one, a used-up OpenCode account never held it, moved it or showed a notice (TC#151, 23.11.2026).
    nonisolated static func quotaSource(
        provider: RuntimeProviderID, bound: AccountID, openCodeAccounts: [AccountID],
    ) -> AccountID? {
        provider == .openCode ? openCodeAccounts.first : bound
    }

    /// The providers that may take the coordinator off an account of `source`: Codex and Claude for every
    /// coordinator. Off OpenCode both open a new conversation (`coordinatorSwitchOpensNewConversation`), so
    /// a Codex target never receives the OpenCode session as its thread (TC#151 review).
    nonisolated static func targetProviders(from _: String) -> Set<String> {
        [WorkerProvider.codex.rawValue, WorkerProvider.claude.rawValue]
    }

    /// The name the held notice gives the coordinator's account; an OpenCode account's own alias, not
    /// its identifier (TC#151).
    nonisolated static func alias(of id: AccountID, claude: String?, codex: String?, openCode: String?) -> String {
        claude ?? codex ?? openCode ?? id.rawValue.uuidString
    }

    static func allowedTargets(from source: AccountID, groups: [CockpitAccountFallbackGroup]) -> Set<AccountID> {
        targetTiers(from: source, groups: groups).first ?? []
    }

    /// The source's own group, then (at a 429 or the reserve, not the early threshold) each linked group
    /// in chain order: a later tier only when no earlier one has a usable account.
    static func targetTiers(
        from source: AccountID, groups: [CockpitAccountFallbackGroup], followsLinks: Bool = false,
    ) -> [Set<AccountID>] {
        guard let own = CockpitAccountFallbackGroups.group(of: source, in: groups) else { return [] }
        let linked = followsLinks ? CockpitAccountFallbackGroups.linkedChain(after: own, in: groups) : []
        return ([own] + linked)
            .map { Set($0.accountIDs).subtracting([source]) }.filter { !$0.isEmpty }
    }
}

extension CockpitRootView {
    /// The coordinator and its assessments use the same quota-based account choice as workers: after a
    /// 429, at its work reserve or at its threshold it moves, while idle, within the user's enabled
    /// fallback group; held at the reserve without a target, it says so (TC#152).
    /// Through the existing coordinator runtime switch, so permissions and the Claude handover stay as
    /// for a manual switch. One try per account episode; a failure is shown, never retried blindly.
    func switchCoordinatorForQuota() async {
        guard let orchestration, CockpitGlobalStopPolicy.shared.workPermit() != nil, !CockpitClaudeMigration.isRunning,
              let current = try? bulkCoordinatorTarget() else { return }
        // A Claude coordinator keeps its Codex binding in the settings; its quota is the Claude account's,
        // an OpenCode coordinator's that of the OpenCode account it runs in.
        guard let source = coordinatorQuotaSource(current) else { return }
        recordCoordinatorRateLimit(orchestration, bound: current.accountID, spends: source)
        let threshold = CockpitAccountFallbackGroups.group(of: source, in: CockpitAccountFallbackGroups.load())?
            .switchThresholdPercent ?? CockpitAccountFallbackGroup.defaultSwitchThreshold
        let (due, reserveBlocked) = coordinatorQuotaDue(source, threshold: threshold)
        guard due, CockpitCoordinatorQuotaSwitch.handled != source, !orchestration.isEvaluating,
              !orchestration.isAnsweringChat, !orchestration.isWaitingToAnswerChat else { return }
        guard let target = coordinatorQuotaTarget(excluding: source, threshold: threshold, atReserve: reserveBlocked)
        else {
            if reserveBlocked {
                postCoordinatorHeldAtReserve(source)
            }
            return
        }
        // The same provider keeps the current model and effort; Claude would otherwise take its default.
        var model = target.account.provider == limitSwitchProvider(source)
            ? current.reasoningEffort.map { (model: current.model, effort: $0) } : nil
        if target.account.provider != limitSwitchProvider(source),
           target.account.provider == WorkerProvider.codex.rawValue {
            // Another provider cannot inherit the current model; without a confirmed one this pass waits.
            await modelCatalogController.load(accountID: target.account.id)
            guard let resolved = coordinatorTargetModel(target) else { return }
            model = resolved
        }
        // Catalog loading can suspend: recheck the source, group and quota before committing a switch.
        let rechecked = coordinatorQuotaTarget(excluding: source, threshold: threshold, atReserve: reserveBlocked)
        guard (try? bulkCoordinatorTarget()).flatMap(coordinatorQuotaSource) == source,
              rechecked?.account.id == target.account.id else { return }
        CockpitCoordinatorQuotaSwitch.handled = source
        // An automatic switch never pins the routine model the user chose apart from the main one.
        let (line, applied) = await switchCoordinator(RuntimeSwitchRequest(
            session: RuntimeSwitchRequest.coordinator, provider: target.account.provider,
            account: target.account.id.rawValue.uuidString, model: model?.model, reasoning: model?.effort,
            origin: .app,
        ), pinsRoutineModel: false)
        if applied {
            orchestration.clearRateLimit()
        }
        postCoordinatorQuotaSwitch(target, line: line, applied: applied)
    }

    /// Whether this pass is due, and whether the source is held at its work reserve. A pass that is not
    /// due ends the account's episode once its rest is known again.
    private func coordinatorQuotaDue(_ source: AccountID, threshold: Int) -> (due: Bool, reserveBlocked: Bool) {
        let reading = coordinatorQuotaReading(source)
        let due = CockpitCoordinatorQuotaSwitch.isDue(
            limitedAt: CockpitCoordinatorQuotaSwitch.limited[source], remaining: reading.remaining,
            threshold: threshold, reserveBlocked: reading.held, now: Date(),
        )
        if !due {
            if reading.known, CockpitCoordinatorQuotaSwitch.handled == source {
                CockpitCoordinatorQuotaSwitch.handled = nil
            }
            CockpitCoordinatorQuotaSwitch.heldShown = nil
        }
        return (due, reading.held)
    }

    /// Keeps each 429 against the account that produced it (recorded by the controller at the error),
    /// so a limited account is no target, and a switched-to account never inherits its backoff. The
    /// controller names the bound account; an OpenCode coordinator's limit is its OpenCode account's.
    private func recordCoordinatorRateLimit(
        _ orchestration: OrchestrationController, bound: AccountID, spends source: AccountID,
    ) {
        guard let limit = orchestration.rateLimited else { return }
        CockpitCoordinatorQuotaSwitch.limited[limit.accountID == bound ? source : limit.accountID] = limit.at
        // Only a local coordinator's 429 (`claude`) is an OpenCode account's limit, never an earlier Codex one.
        if limit.accountID == bound, limit.claude {
            noteCoordinatorFreeLimit(source, at: limit.at)
        }
        if limit.accountID != bound {
            orchestration.clearRateLimit()
        }
    }

    /// The account whose quota the coordinator spends (`CockpitCoordinatorQuotaSwitch.quotaSource`).
    private func coordinatorQuotaSource(_ current: SessionRuntimeTarget) -> AccountID? {
        CockpitCoordinatorQuotaSwitch.quotaSource(
            provider: current.provider, bound: current.accountID,
            openCodeAccounts: OpenCodeWorkTargets.shared.accountIDs,
        )
    }

    private func postCoordinatorQuotaSwitch(_ target: AccountBalancer.Ranked, line: String, applied: Bool) {
        let outcome = applied ? "applied" : "failed"
        CockpitOrchestrationLog.logger.notice(
            "coordinator quota switch to \(target.account.provider, privacy: .public): \(outcome, privacy: .public)",
        )
        // An applied switch needs nothing from the user (`CockpitQuotaNotices`); the log above keeps it.
        guard CockpitQuotaNotices.needsUser(applied: applied, early: false, retries: false) else { return }
        let rest = target.remaining.map { " (\(Int($0)) % frei)" } ?? ""
        CockpitSessionNotices.post(.init(
            kind: .limitSwitch,
            title: String(localized: "Koordinator: Kontowechsel fehlgeschlagen", bundle: .main),
            body: "\(target.account.alias)\(rest) · \(line)",
        ), sessionID: nil)
    }

    /// Without a usable linked account the coordinator stays at its reserve; the user must see that
    /// (TC#152), once per episode, instead of a silently idle coordinator: which account, until when and
    /// what to do (TC#151: the notice named neither, so a coordinator stood still for days unnoticed).
    private func postCoordinatorHeldAtReserve(_ source: AccountID) {
        guard CockpitCoordinatorQuotaSwitch.heldShown != source else { return }
        CockpitCoordinatorQuotaSwitch.heldShown = source
        CockpitOrchestrationLog.logger.notice("coordinator quota switch: held at reserve, no target")
        CockpitSessionNotices.post(.init(
            kind: .limitSwitch,
            title: String(localized: "Koordinator hängt an der Kontoreserve", bundle: .main),
            body: CockpitCoordinatorQuotaSwitch.heldBody(
                alias: coordinatorAccountAlias(source), until: coordinatorBlockedUntil(source),
            ),
        ), sessionID: nil)
    }

    private func coordinatorAccountAlias(_ id: AccountID) -> String {
        CockpitCoordinatorQuotaSwitch.alias(
            of: id, claude: ClaudeAccountsController.shared.account(id)?.alias,
            codex: accountController.accounts.first { $0.id == id }?.alias,
            openCode: OpenCodeSessionSupport.isOpenCodeAccount(id) ? OpenCodeSessionSupport.alias(of: id) : nil,
        )
    }

    /// The latest reset among the used-up windows that hold the coordinator: the plan's and its own model's
    /// week, never another model's; nil when no reading names one.
    private func coordinatorBlockedUntil(_ id: AccountID) -> Date? {
        if let openCode = openCodeCoordinatorBlockedUntil(id) {
            return openCode
        }
        guard ClaudeSessionSupport.isClaude(id) else {
            return Self.exhaustedUntil(usageController.state(for: id))
        }
        let usage = CockpitUsageBridge.shared.claude[id.rawValue.uuidString]
        let reserve = Double(fallbackReserve(id)), now = Date()
        let model = orchestration?.state.settings.modelStrategy.selection?.model ?? ""
        let own = usage?.modelWeeks.filter { !$0.key.isEmpty && model.localizedCaseInsensitiveContains($0.key) }
        let windows = [usage?.fiveHour, usage?.sevenDay].compactMap(\.self) + (own.map { Array($0.values) } ?? [])
        return windows.filter { $0.applies(at: now) && $0.remainingPercent <= reserve }.compactMap(\.resetsAt).max()
    }

    /// Quota can rank only accounts the user explicitly linked to this source. Leaving the reserve, a target
    /// must stand above both the switch threshold and its own reserve, and no held account is a target, or
    /// two accounts would trade the coordinator back and forth, each time with a new conversation (TC#152).
    private func coordinatorQuotaTarget(
        excluding source: AccountID, threshold: Int, atReserve: Bool = false,
    ) -> AccountBalancer.Ranked? {
        let cooling = CockpitCoordinatorQuotaSwitch.cooling(CockpitCoordinatorQuotaSwitch.limited, now: Date())
        let claude = ClaudeAccountsController.shared
        let provider = limitSwitchProvider(source)
        let providers = CockpitCoordinatorQuotaSwitch.targetProviders(from: provider)
        let accounts = registryAccounts()
        let limited = CockpitCoordinatorQuotaSwitch.cooling(CockpitCoordinatorQuotaSwitch.limited, now: Date())
            .contains(source)
        let tiers = CockpitCoordinatorQuotaSwitch.targetTiers(
            from: source, groups: CockpitAccountFallbackGroups.load(),
            followsLinks: limited || atReserve || sourceQuotaIsExhausted(source),
        )
        for (tier, allowed) in tiers.enumerated() {
            let candidates = accounts.filter {
                allowed.contains($0.id) && providers.contains($0.provider) && $0.id != source && !cooling
                    .contains($0.id)
                    // A saved Claude subscription may keep its usage window after its sign-in ended.
                    && ($0.provider != WorkerProvider.claude.rawValue || claude.loginState($0.id)?.isUsable == true)
            }
            // A linked group's account is judged like a worker's target at the limit: above its own reserve.
            let usable = AccountBalancer.rank(candidates, model: "", now: Date()).filter {
                let reserve = fallbackReserve($0.account.id)
                let floor = tier > 0 ? reserve : atReserve ? max(threshold, reserve) : threshold
                // A held account is never a target: two of them would trade the coordinator back and forth.
                return $0.standing != .creditsOnly && ($0.remaining ?? 0) > Double(floor)
                    && CockpitAccountWorkReserve.shared.blocked[$0.account.id] == nil
            }
            if let target = usable.first(where: { $0.account.provider == provider }) ?? usable.first {
                return target
            }
        }
        return nil
    }

    /// A Codex target takes its catalog's default model with the current effort where offered.
    private func coordinatorTargetModel(_ target: AccountBalancer.Ranked) -> (model: String, effort: String)? {
        guard case let .available(catalog) = modelCatalogController.state(for: target.account.id),
              let model = catalog.visibleModels.first(where: \.isDefault) ?? catalog.visibleModels.first
        else { return nil }
        let efforts = model.reasoningOptions.map(\.effort)
        let wanted = orchestration?.state.settings.modelStrategy.selection?.reasoningEffort
        let effort = wanted.flatMap { efforts.contains($0) ? $0 : nil }
            ?? (efforts.contains("medium") ? "medium" : efforts.first)
        return effort.map { (model.model, $0) }
    }
}
