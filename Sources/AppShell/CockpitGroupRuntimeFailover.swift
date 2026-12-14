import CodexAPI
import CoreDomain
import Foundation
import OrchestrationFeature

/// The account each group session was moved off in its current reserve episode. An episode ends once
/// that account is above its reserve again, so a failed switch is tried once, not every 30 seconds.
@MainActor
enum CockpitGroupSwitchEpisodes {
    static var handled: [SessionID: AccountID] = [:]
    /// Targets a session's switch failed on in its current episode, by source account: the next pass
    /// tries the next member instead of giving up after the first broken target.
    static var failedTargets: [SessionID: [AccountID: Set<AccountID>]] = [:]
    /// Sessions whose episode was used up by an early (threshold) attempt: reaching the hard limit or
    /// reserve opens a new attempt there, where any member with room may take over.
    static var earlyHandled: Set<SessionID> = []
    /// The source account the coordinator was last tried off, under the same episode rule.
    static var coordinatorHandled: AccountID?
    /// The ranked target each source's group policy last chose (TC#48), held against near ties.
    static var rankedTargets: [AccountID: AccountID] = [:]
    static var lastSignInCheck = Date.distantPast
    /// `/usage` is read every five minutes; anything older is no evidence for a switch.
    static let claudeUsageFreshness: TimeInterval = 15 * 60
}

extension CockpitLimitSwitch {
    /// An explicit override wins. Codex account changes otherwise preserve model and effort;
    /// provider handoffs use the existing automatic selection on the target.
    nonisolated static func groupChoice(
        sourceProvider: String, sourceAccountID: AccountID, model: String, effort: String?,
        override: (model: String, effort: String)?, target: NewSessionTaskRequest.Candidate,
        coordinator: Runtime?, defaultModel: String?,
    ) -> Choice? {
        func choice(_ model: String, _ effort: String) -> Choice {
            .init(
                provider: target.provider, accountID: target.accountID, alias: target.alias,
                model: model, effort: effort,
            )
        }
        // DeepSeek only takes over DeepSeek work, in a group as everywhere else.
        guard admits(sourceProvider: sourceProvider, target: target) else { return nil }
        if let override {
            let offered = target.models.contains { $0.id == override.model && $0.efforts.contains(override.effort) }
            return offered ? choice(override.model, override.effort) : nil
        }
        if sourceProvider == WorkerProvider.codex.rawValue, target.provider == sourceProvider {
            guard let effort,
                  target.models.contains(where: { $0.id == model && $0.efforts.contains(effort) })
            else { return nil }
            return choice(model, effort)
        }
        if let automatic = Self.target(
            sourceProvider: sourceProvider, sourceAccountID: sourceAccountID, model: model, effort: effort,
            candidates: [target], remaining: [:], coordinator: coordinator,
        ) {
            return automatic
        }
        guard let fallback = target.models.first(where: { $0.id == defaultModel }) ?? target.models.first,
              let chosen = [effort].compactMap(\.self).first(where: fallback.efforts.contains)
              ?? (fallback.efforts.contains("medium") ? "medium" : fallback.efforts.first)
        else { return nil }
        return choice(fallback.id, chosen)
    }

    nonisolated static func admits(sourceProvider: String, target: NewSessionTaskRequest.Candidate) -> Bool {
        target.provider != WorkerProvider.deepseek.rawValue || sourceProvider == WorkerProvider.deepseek.rawValue
    }
}

extension CockpitRootView {
    /// The remaining share with a fresh reading from the account's own provider; `nil` without one.
    func fallbackRemaining(_ accountID: AccountID) -> Double? {
        guard ClaudeSessionSupport.isClaude(accountID) else {
            return AntigravitySessionSupport.nonClaudeRemaining(accountID, usage: usageController.state(for: accountID))
        }
        guard let usage = CockpitUsageBridge.shared.claude[accountID.rawValue.uuidString] else { return nil }
        let age = Date().timeIntervalSince(usage.capturedAt)
        return (0 ... CockpitGroupSwitchEpisodes.claudeUsageFreshness).contains(age)
            ? Self.claudeRemaining(usage, model: "") : nil
    }

    /// The account's own reserve; there is no separate group reserve.
    func fallbackReserve(_ accountID: AccountID) -> Int {
        Self.ownReserve(
            claude: ClaudeAccountsController.shared.account(accountID)?.workReservePercent,
            openCode: OpenCodeAccountsController.shared.account(accountID)?.workReservePercent,
            antigravity: AntigravityAccountsController.shared.account(accountID)?.workReservePercent,
            managed: accountController.accounts.first { $0.id == accountID }?.workReservePercent,
        )
    }

    /// Walk past targets that would be absent from the launch candidates, including automatic
    /// Claude members whose models have all reached their own reserves.
    func memberCanRun(_ member: CockpitAccountFallbackMember) -> Bool {
        guard CockpitAccountWorkReserve.shared.blocked[member.accountID] == nil else { return false }
        var models = Self.candidateModels(modelCatalogController.state(for: member.accountID))
        if ClaudeSessionSupport.isClaude(member.accountID) {
            let usage = CockpitUsageBridge.shared.claude[member.accountID.rawValue.uuidString]
            let reserve = fallbackReserve(member.accountID)
            models = models.filter { Self.claudeRemaining(usage, model: $0.id).map { $0 > Double(reserve) } ?? true }
        }
        return member.canRun(models: models)
    }

    /// Claude sign-in is only known after a CLI check; groups need it before a Claude account can be a target.
    func refreshFallbackGroupSignIns() async {
        let claude = ClaudeAccountsController.shared
        let members = CockpitAccountFallbackGroups.load().filter(\.enabled).flatMap(\.accountIDs)
        // An API member counts by its stored key (`isReady`); by sign-in alone it stayed unknown for good.
        let unknown = members.contains { claude.account($0) != nil && claude.isReady($0) == nil }
        // A missing or signed-out state is checked again every five minutes, not on every pass.
        let unconfirmed = members.contains { claude.account($0) != nil && claude.isReady($0) != true }
        guard unknown || (unconfirmed && Date().timeIntervalSince(CockpitGroupSwitchEpisodes.lastSignInCheck) > 300)
        else { return }
        CockpitGroupSwitchEpisodes.lastSignInCheck = Date()
        await claude.refreshStatuses()
    }

    /// Runs on every pass, also without a policy, so a recovered account opens a new episode.
    func endGroupSwitchEpisodes() {
        /// Only a confirmed reading above the reserve and the group's threshold ends an episode;
        /// missing usage keeps it.
        func recovered(_ id: AccountID) -> Bool {
            fallbackRemaining(id) != nil && !groupSourceIsDue(id)
        }
        reopenEarlyEpisodesAtHardLimit()
        CockpitGroupSwitchEpisodes.handled = CockpitGroupSwitchEpisodes.handled.filter { !recovered($0.value) }
        CockpitGroupSwitchEpisodes.failedTargets = CockpitGroupSwitchEpisodes.failedTargets.compactMapValues {
            let open = $0.filter { !recovered($0.key) }
            return open.isEmpty ? nil : open
        }
        if let handled = CockpitGroupSwitchEpisodes.coordinatorHandled, recovered(handled) {
            CockpitGroupSwitchEpisodes.coordinatorHandled = nil
        }
    }

    /// Claude on either side or an automatic model needs the one runtime switch (ADR 0025).
    func usesRuntimeSwitch(_ policy: CockpitAccountExhaustionFallbackPolicy) -> Bool {
        policy.model.isEmpty || ClaudeSessionSupport.isClaude(policy.sourceAccountID)
            || ClaudeSessionSupport.isClaude(policy.targetAccountID)
    }

    /// Open or running sessions on the source move through the same guarded path as a manual switch,
    /// each once per reserve episode; goal, history and tile stay bound as there.
    func failOverThroughRuntimeSwitch(
        _ policy: CockpitAccountExhaustionFallbackPolicy, permit: CockpitGlobalStopPermit,
    ) async {
        let pending = groupSwitchPending(policy)
        let coordinatorDue = orchestration?.state.settings.orchestratorAccountID == policy.sourceAccountID
            && CockpitGroupSwitchEpisodes.coordinatorHandled != policy.sourceAccountID
            && !ClaudeSessionSupport.isClaude(policy.targetAccountID)
        let candidates = !pending.isEmpty || coordinatorDue
            ? await limitSwitchCandidates() : []
        guard let target = candidates.first(where: { $0.accountID == policy.targetAccountID }),
              CockpitGlobalStopPolicy.shared.isCurrent(permit), fallbackPolicyStillApplies(policy)
        else { return }
        // Above the account's own reserve this is the group's early switch: it waits for a turn to end.
        let early = isEarlyGroupSwitch(policy.sourceAccountID)
        // A coordinator busy with chat or another transfer defers; that pass does not use up the episode.
        // Early, an assessment in progress defers it too: only the hard limit may interrupt one.
        if coordinatorDue, !early || orchestration?.isEvaluating != true,
           await failOverGroupCoordinator(policy, target: target) {
            CockpitGroupSwitchEpisodes.coordinatorHandled = policy.sourceAccountID
        }
        for session in pending where !Task.isCancelled {
            // Another switch running now would refuse this one; the next pass tries again.
            guard !CockpitClaudeMigration.isRunning else { return }
            guard CockpitGlobalStopPolicy.shared.isCurrent(permit), fallbackPolicyStillApplies(policy),
                  let current = workspaceSessions.first(where: { $0.id == session.id }),
                  current.accountID == policy.sourceAccountID,
                  // Checked again after the awaits: a sleep or its rebind may have begun meanwhile.
                  !Self.groupSwitchHolds(current.id) else { continue }
            // Never interrupt running, unknown or asking work early; a later pass finds it resting.
            // Ceiling: a session that never rests until its hard limit moves on through that limit.
            if early {
                let status = sessionStatus(for: current)
                guard !status.mayBeBusy, status != .waiting else { continue }
            }
            guard let member = groupTarget(for: current, policy: policy, early: early),
                  let chosen = candidates.first(where: { $0.accountID == member.accountID }) else {
                markGroupHandled(current.id, source: policy.sourceAccountID, early: early)
                reportGroupSwitchGap(current, failure: withCreditGap(String(
                    localized: "Kein weiteres Konto der Wechselgruppe ist verfügbar.", bundle: .main,
                ), after: current.accountID), early: early)
                continue
            }
            await moveGroupSession(
                current, policy: policy, target: chosen, override: member.override, permit: permit, early: early,
            )
        }
    }

    private func moveGroupSession(
        _ current: WorkspaceSession, policy: CockpitAccountExhaustionFallbackPolicy,
        target: NewSessionTaskRequest.Candidate, override: (model: String, effort: String)?,
        permit: CockpitGlobalStopPermit, early: Bool,
    ) async {
        let toClaude = ClaudeSessionSupport.isClaude(target.accountID)
        // A stopped tile without a native thread only changes its account, as before. A running
        // one waits for its thread to bind, and a Claude target needs a thread to hand over; both
        // stay unhandled, so a later pass in this episode still moves them.
        if !current.isClaudeSession, current.threadID == nil {
            guard !toClaude, runtimeStore.runtime(for: current.id)?.lifecycle.isRunning != true else { return }
            markGroupHandled(current.id, source: policy.sourceAccountID, early: early)
            await moveUnboundSession(current, to: target.accountID)
            return
        }
        // A handoff to Claude turns the objective into an active `/goal`, and a Claude switch rebinds
        // the conversation; a goal the user paused stays paused on its account instead.
        guard !userPausedGoal(current) else { return }
        if !current.isClaudeSession, toClaude, await !codexGoalPermitsAutomaticHandoff(current) {
            return
        }
        guard let choice = groupChoice(for: current, override: override, target: target) else {
            markGroupHandled(current.id, source: policy.sourceAccountID, early: early)
            reportGroupSwitchGap(current, failure: String(
                localized: "Das nächste Konto der Wechselgruppe bietet kein passendes Modell.", bundle: .main,
            ), early: early)
            return
        }
        // Checked again right before the switch: a stop, pause or rebinding during the reads holds.
        let transition = accountSwitchTransition(current, choice: choice)
        let refusal = groupSwitchRefusal(
            current, policy: policy, target: choice.accountID, transition: transition, permit: permit,
        )
        var retries = false
        guard await applyLimitSwitch(
            current, choice: choice, transition: transition, early: early,
            nextCandidate: { failure in
                let next = nextGroupCandidate(
                    after: failure,
                    session: current,
                    policy: policy,
                    failed: choice,
                    early: early,
                )
                retries = next != nil
                return next
            }, authorize: { refusal() == nil }, refusal: refusal,
        ) else { return }
        if !retries {
            markGroupHandled(current.id, source: policy.sourceAccountID, early: early)
        }
    }

    func userPausedGoal(_ session: WorkspaceSession) -> Bool {
        CockpitManualGoalPauses.holds(session) || CockpitClaudeGoalWaits.wait(for: session.id)?.isManual == true
    }

    /// Only an active goal, no goal, or one the reserve paused itself may be handed over; a read
    /// failure is no evidence and keeps the session where it is.
    private func codexGoalPermitsAutomaticHandoff(_ session: WorkspaceSession) async -> Bool {
        guard !CockpitManualGoalPauses.holds(session), let thread = session.threadID, let sessionCommands
        else { return false }
        do {
            let goal = try await sessionCommands.readThreadGoal(accountID: session.accountID, threadID: thread)
            return goal?.state != .paused || CockpitAccountWorkReserve.shared.pausedAtReserve.contains(session.id)
        } catch {
            return false
        }
    }

    private func groupChoice(
        for session: WorkspaceSession, override: (model: String, effort: String)?,
        target: NewSessionTaskRequest.Candidate,
    ) -> CockpitLimitSwitch.Choice? {
        CockpitLimitSwitch.groupChoice(
            sourceProvider: limitSwitchProvider(session.accountID), sourceAccountID: session.accountID,
            model: session.model, effort: session.reasoning.isEmpty ? nil : session.reasoning,
            override: override, target: target,
            coordinator: limitSwitchCoordinatorRuntime(), defaultModel: groupDefaultModel(target.accountID),
        )
    }

    func groupDefaultModel(_ accountID: AccountID) -> String? {
        guard case let .available(catalog) = modelCatalogController.state(for: accountID) else { return nil }
        return catalog.visibleModels.first(where: \.isDefault)?.model
    }

    /// A Codex coordinator follows a group only to another Codex account, through its existing transfer.
    /// A Claude target leaves it where it is; a Claude or OpenCode coordinator has no thread to transfer.
    private func failOverGroupCoordinator(
        _ policy: CockpitAccountExhaustionFallbackPolicy, target: NewSessionTaskRequest.Candidate,
    ) async -> Bool {
        guard let settings = orchestration?.state.settings, let selection = settings.modelStrategy.selection,
              Self.coordinatorTransfersCodexThread(settings),
              let choice = CockpitLimitSwitch.groupChoice(
                  sourceProvider: limitSwitchProvider(policy.sourceAccountID),
                  sourceAccountID: policy.sourceAccountID, model: selection.model,
                  effort: selection.reasoningEffort,
                  override: policy.model.isEmpty ? nil : (policy.model, policy.reasoningEffort),
                  target: target, coordinator: nil, defaultModel: groupDefaultModel(policy.targetAccountID),
              ) else { return false }
        return await failOverCoordinator(CockpitAccountExhaustionFallbackPolicy(
            sourceAccountID: policy.sourceAccountID, targetAccountID: policy.targetAccountID,
            model: choice.model, reasoningEffort: choice.effort, enabled: true,
        ))
    }
}
