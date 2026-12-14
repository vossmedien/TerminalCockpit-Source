import CodexAPI
import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature
import UsageFeature

/// Only accounts explicitly linked in a group can receive its work.
@MainActor
enum CockpitAccountFailover {
    static let interval: Duration = .seconds(30)
    static var isRunning = false
}

extension CockpitRootView {
    func runAccountFailoverLoop() async {
        guard !CockpitAccountFailover.isRunning else { return }
        CockpitAccountFailover.isRunning = true
        defer { CockpitAccountFailover.isRunning = false }
        // Abfrageschleife: 30 s Takt als Netz; Quelle sind Zeilenänderungen der Usage-Übersicht, Ablösung durch Ereignis mit 5 min Netz.
        while !Task.isCancelled {
            // Under the launch hold no provider CLI starts (AC-S5): usage reads and sign-in checks wait
            // for the release; reserves work from the last readings, no session or coordinator moves.
            if !recoveryDecisionGate.holdsAutomaticWork {
                await usageController.refresh()
                await refreshFallbackGroupSignIns()
            }
            await OpenCodeWorkTargets.shared.refresh()
            await synchronizeAccountWorkReserves()
            if !recoveryDecisionGate.holdsAutomaticWork {
                CockpitAccountWorkReserve.shared.usageSettled = true
                await failOverUsageLimitedSessions()
                await switchCoordinatorForQuota()
            }
            await protectSessionsAtWorkReserve()
            try? await Task.sleep(for: CockpitAccountFailover.interval)
        }
    }

    /// A fresh reading at the source account's reserve triggers the explicit destination policy.
    func failOverUsageLimitedSessions() async {
        guard let permit = CockpitGlobalStopPolicy.shared.workPermit(),
              !CockpitClaudeMigration.isRunning, isPrimaryWindow, didBootstrapWorkspace else { return }
        endGroupSwitchEpisodes()
        await refreshFallbackGroupCatalogs()
        guard CockpitGlobalStopPolicy.shared.isCurrent(permit) else { return }
        for policy in accountFallbackPolicies() where !Task.isCancelled {
            guard CockpitGlobalStopPolicy.shared.isCurrent(permit) else { return }
            await failOverSessions(using: policy, permit: permit)
        }
    }

    func accountFallbackPolicies() -> [CockpitAccountExhaustionFallbackPolicy] {
        let global = CockpitAccountExhaustionFallbackPolicy.load(key: CockpitAccountExhaustionFallbackPolicy.globalKey)
        return (global.map { [$0] } ?? []) + configuredFallbackPolicies().filter {
            $0.sourceAccountID != global?.sourceAccountID && $0.sourceAccountID != global?.targetAccountID
        }
    }

    private func configuredFallbackPolicies() -> [CockpitAccountExhaustionFallbackPolicy] {
        // A saved empty group list explicitly disables the old fixed policy as well.
        guard UserDefaults.cockpit.object(forKey: CockpitAccountFallbackGroups.key) != nil else {
            return CockpitAccountExhaustionFallbackPolicy.load().map { [$0] } ?? []
        }
        let groups = CockpitAccountFallbackGroups.load()
        return groups.filter(\.enabled).flatMap { group in
            group.accountIDs.filter(groupSourceIsDue).compactMap { source in
                // An early switch only moves to a member above the threshold, so it cannot bounce;
                // at the hard limit or reserve any member with room beats none, linked groups included.
                let early = !sourceQuotaIsExhausted(source)
                guard let target = rankedGroupTarget(
                    after: source, in: groups, followsLinks: !early, records: true,
                    canTake: { groupMemberCanTakeOver($0, in: $1, early: early) },
                )?.member else { return nil }
                // An empty model leaves the choice to the automatic switch on the target.
                return CockpitAccountExhaustionFallbackPolicy(
                    sourceAccountID: source, targetAccountID: target.accountID,
                    model: target.override?.model ?? "", reasoningEffort: target.override?.effort ?? "",
                    enabled: true,
                )
            }
        }
    }

    /// Refresh viable targets before the synchronous policy checks, including pinned models.
    /// A prior catalog failure must not keep an otherwise usable group member unreachable.
    func refreshFallbackGroupCatalogs(sources: Set<AccountID> = []) async {
        let groups = CockpitAccountFallbackGroups.load()
        let due = groups
            .filter { $0.enabled && $0.accountIDs.contains { sources.contains($0) || groupSourceIsDue($0) } }
        // Linked groups are targets at the hard limit too: their pinned models need a catalog as well.
        let reachable = due + due.flatMap { CockpitAccountFallbackGroups.linkedChain(after: $0, in: groups) }
        let targets = Set(reachable.flatMap(\.accountIDs)).filter {
            targetQuotaIsAvailable($0) && targetAccountIsAvailable($0)
        }
        for accountID in targets where !Task.isCancelled {
            if Self.candidateModels(modelCatalogController.state(for: accountID)).isEmpty {
                await modelCatalogController.load(accountID: accountID, forceRefresh: true)
            }
        }
    }

    private func failOverSessions(
        using policy: CockpitAccountExhaustionFallbackPolicy, permit: CockpitGlobalStopPermit,
    ) async {
        // An early group switch (threshold, not yet the reserve) always takes the runtime path: it
        // alone waits for resting sessions; a pinned model stays pinned there as the member override.
        if usesRuntimeSwitch(policy) || isEarlyGroupSwitch(policy.sourceAccountID) {
            return await failOverThroughRuntimeSwitch(policy, permit: permit)
        }
        guard sourceQuotaIsExhausted(policy.sourceAccountID), targetQuotaIsAvailable(policy.targetAccountID),
              targetAccountIsAvailable(policy.targetAccountID), await targetModelIsAvailable(policy),
              CockpitGlobalStopPolicy.shared.isCurrent(permit), fallbackPolicyStillApplies(policy),
              sourceQuotaIsExhausted(policy.sourceAccountID), targetQuotaIsAvailable(policy.targetAccountID)
        else { return }
        let eligible = workspaceSessions.filter {
            workspaceTiles.isVisible($0.id) || runtimeStore.runtime(for: $0.id)?.lifecycle.isRunning == true
        }
        do {
            var batch = try globalFailoverBatch(policy, sessions: eligible)
            if batch.map(permitsCoordinatorFailover) ?? true {
                await failOverCoordinator(policy)
                if orchestration?.state.settings.orchestratorAccountID == policy.targetAccountID {
                    batch?.completeCoordinator()
                    try batch?.save()
                }
            }
            for source in eligible where !source.isClaudeSession {
                guard CockpitGlobalStopPolicy.shared.isCurrent(permit), !Task.isCancelled,
                      targetQuotaIsAvailable(policy.targetAccountID), fallbackPolicyStillApplies(policy),
                      sourceQuotaIsExhausted(policy.sourceAccountID) else { return }
                guard let current = workspaceSessions.first(where: { $0.id == source.id }),
                      !isReportedBoardIntake(current.id),
                      batch?.contains(current) ?? (current.accountID == policy.sourceAccountID)
                else { continue }
                if current.threadID == nil {
                    await moveUnboundSession(current, to: policy.targetAccountID)
                } else {
                    await failOverBoundSession(current, using: policy)
                }
                if workspaceSessions.first(where: { $0.id == current.id })?.accountID == policy.targetAccountID {
                    batch?.complete(current.id)
                    try batch?.save()
                }
            }
        } catch { orchestration?.reportConnectionError(error) }
    }

    func fallbackPolicyStillApplies(_ policy: CockpitAccountExhaustionFallbackPolicy) -> Bool {
        accountFallbackPolicies().contains(policy)
    }

    private func globalFailoverBatch(
        _ policy: CockpitAccountExhaustionFallbackPolicy, sessions: [WorkspaceSession],
    ) throws -> CockpitGlobalFailoverBatch? {
        guard policy.includesAllSessions == true else { return nil }
        if let existing = CockpitGlobalFailoverBatch.load(), existing.policy == policy {
            return existing
        }
        // The previous trigger had no binding snapshot. It cannot authorize a fresh machine-wide move.
        guard CockpitAccountExhaustionFallbackPolicy.load(
            key: CockpitAccountExhaustionFallbackPolicy.triggeredKey,
        ) != policy else { throw CockpitGlobalStopPolicyError.stalePermit }
        let settings = orchestration?.state.settings
        let batch = CockpitGlobalFailoverBatch(
            policy: policy,
            bindings: sessions.filter { !$0.isClaudeSession && $0.accountID != policy.targetAccountID }
                .map(CockpitGlobalFailoverBatch.Binding.init),
            coordinatorAccountID: settings?.orchestratorAccountID,
            coordinatorThreadID: settings?.orchestratorThreadID,
        )
        try batch.save()
        return batch
    }

    private func permitsCoordinatorFailover(_ batch: CockpitGlobalFailoverBatch) -> Bool {
        !batch.coordinatorCompleted
            && orchestration?.state.settings.orchestratorAccountID == batch.coordinatorAccountID
            && orchestration?.state.settings.orchestratorThreadID == batch.coordinatorThreadID
    }

    func sourceQuotaIsExhausted(_ accountID: AccountID) -> Bool {
        let policy = CockpitAccountExhaustionFallbackPolicy.load(key: CockpitAccountExhaustionFallbackPolicy.globalKey)
        let threshold = policy?.sourceAccountID == accountID ? policy?.sourceRemainingPercent : nil
        return CockpitAccountFallbackGroups.reachedReserve(
            remaining: fallbackRemaining(accountID), reserve: threshold ?? fallbackReserve(accountID),
        )
    }

    /// A due group member above its own reserve: only its group's threshold moves it, between turns.
    /// Never true for the global policy's source, which keeps its exact former behavior.
    func isEarlyGroupSwitch(_ accountID: AccountID) -> Bool {
        let global = CockpitAccountExhaustionFallbackPolicy.load(key: CockpitAccountExhaustionFallbackPolicy.globalKey)
        return global?.sourceAccountID != accountID && !sourceQuotaIsExhausted(accountID) && groupSourceIsDue(accountID)
    }

    /// A group member hands its sessions on at its reserve or, earlier, at its group's switch
    /// threshold; only a fresh reading counts. Outside a group this is the reserve alone.
    func groupSourceIsDue(_ accountID: AccountID) -> Bool {
        if sourceQuotaIsExhausted(accountID) {
            return true
        }
        guard let group = CockpitAccountFallbackGroups.group(of: accountID, in: CockpitAccountFallbackGroups.load()),
              group.switchThresholdPercent > 0 else { return false }
        return CockpitAccountFallbackGroups.reachedReserve(
            remaining: fallbackRemaining(accountID), reserve: group.switchThresholdPercent,
        )
    }

    /// A member that can take a source's sessions now: available, a model it can run, confirmed room
    /// above its own reserve and, for an early switch, above the group's threshold. An API member has no
    /// reading to prove that threshold: it takes work at the reserve or the hard limit, not early.
    /// A member billed per use is never an automatic target (TC#117, `CockpitLimitSwitch.targetCanStart`).
    func groupMemberCanTakeOver(_ id: AccountID, in group: CockpitAccountFallbackGroup, early: Bool) -> Bool {
        !accountBillsPerUse(id) && targetQuotaIsAvailable(id) && targetAccountIsAvailable(id)
            && (!early || CockpitAccountFallbackGroups.hasRoom(
                remaining: fallbackRemaining(id), reserve: group.switchThresholdPercent,
            ))
            && group.members.first { $0.accountID == id }.map(memberCanRun) == true
    }

    func targetQuotaIsAvailable(_ accountID: AccountID) -> Bool {
        // A refused subscription (payment past due) takes no work, whatever its window reads (TC#165).
        guard accountSubscriptionRefusal(accountID) == nil else { return false }
        let policy = CockpitAccountExhaustionFallbackPolicy.load(key: CockpitAccountExhaustionFallbackPolicy.globalKey)
        if policy?.targetAccountID == accountID, policy?.allowsExistingCredits == true,
           CockpitAccountWorkReserve.creditsAvailable(usageController.state(for: accountID)) {
            return true
        }
        // An OpenCode account has no quota window the Cockpit could read: it takes the work in its
        // group's order until its own last turn hit a limit, then the group passes on (ADR 0039,
        // Nachtrag 2.11.2026). Its reserve still applies where the user set one.
        if OpenCodeSessionSupport.isOpenCodeAccount(accountID) {
            return CockpitAccountFallbackGroups.openCodeTargetHasRoom(
                reservePercent: OpenCodeAccountsController.shared.account(accountID)?.workReservePercent,
                limited: OpenCodeFreeLimitState.limitedAccounts().contains(accountID.rawValue.uuidString),
            )
        }
        // A member billed per use takes work only where the start admission would launch it: at its native
        // spend limit it is refused there (`newSessionTaskCandidates`), so the group passes on to the next one.
        return CockpitAccountFallbackGroups.targetHasRoom(
            remaining: fallbackRemaining(accountID), reserve: fallbackReserve(accountID),
            billsPerUse: accountBillsPerUse(accountID),
            admissionRefusal: quotaRefusal(accountID) ?? accountOutOfCredit(accountID),
        )
    }

    func targetAccountIsAvailable(_ accountID: AccountID) -> Bool {
        if OpenCodeSessionSupport.isOpenCodeAccount(accountID) {
            // Listed and signed in, from the cached login state: an unlisted account never takes
            // work, and no login database is read on the main actor (ADR 0039, Nachtrag 3.11.2026).
            return OpenCodeWorkTargets.shared.isWorkTarget(accountID)
        }
        if ClaudeSessionSupport.isClaude(accountID) {
            return ClaudeAccountsController.shared.isReady(accountID) == true
        }
        return accountController.accounts.contains {
            $0.id == accountID && $0.status.permitsSessionCreation && $0.usageProvider != .deepseek
        }
    }

    private func targetModelIsAvailable(_ policy: CockpitAccountExhaustionFallbackPolicy) async -> Bool {
        await modelCatalogController.load(accountID: policy.targetAccountID, forceRefresh: true)
        guard case let .available(catalog) = modelCatalogController.state(for: policy.targetAccountID) else {
            return false
        }
        return catalog.visibleModels.contains {
            $0.model == policy.model && $0.reasoningOptions.contains { $0.effort == policy.reasoningEffort }
        }
    }
}
