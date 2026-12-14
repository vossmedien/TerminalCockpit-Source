import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature

/// Which account a limit or group switch may target, what the target can start, and the checks that
/// must hold before the bulk path stops the source at all.
extension CockpitRootView {
    /// The provider name the candidates use: xAI and DeepSeek stay apart from Codex.
    func limitSwitchProvider(_ accountID: AccountID?) -> String {
        guard let accountID else { return WorkerProvider.codex.rawValue }
        if ClaudeSessionSupport.isClaude(accountID) {
            return WorkerProvider.claude.rawValue
        }
        // An OpenCode account has no managed profile: without this line its sessions would read as
        // Codex work and a cross-provider fallback would take them.
        if OpenCodeSessionSupport.isOpenCodeAccount(accountID) {
            return RuntimeProviderID.openCode.rawValue
        }
        if AntigravitySessionSupport.isAntigravityAccount(accountID) {
            return RuntimeProviderID.antigravity.rawValue
        }
        return Self.candidateProvider(accountController.accounts.first { $0.id == accountID }?.usageProvider).id
    }

    func limitSwitchRemaining(_ candidates: [NewSessionTaskRequest.Candidate]) -> [AccountID: Double] {
        candidates.reduce(into: [:]) { result, candidate in
            result[candidate.accountID] = candidate.provider == WorkerProvider.claude.rawValue
                ? Self.claudeRemaining(
                    CockpitUsageBridge.shared.claude[candidate.accountID.rawValue.uuidString],
                    model: "",
                )
                : CockpitAccountWorkReserve.remaining(usageController.state(for: candidate.accountID))
        }
    }

    func limitSwitchCoordinatorRuntime() -> CockpitLimitSwitch.Runtime? {
        guard let settings = orchestration?.state.settings, let selection = settings.modelStrategy.selection
        else { return nil }
        let provider = selection.effectiveProvider == .claudeCode
            ? WorkerProvider.claude.rawValue : limitSwitchProvider(settings.orchestratorAccountID)
        return .init(provider: provider, model: selection.model, effort: selection.reasoningEffort)
    }

    /// The accounts this session just left, and every switch group member billed per use: excluded, such a
    /// member counts as unable to take the work, so the group passes on and its exhaustion stays decidable.
    func limitSwitchExcluded(_ session: WorkspaceSession) -> Set<AccountID> {
        CockpitLimitSwitch.excluded(session.id, remaining: fallbackRemaining).union(
            CockpitAccountFallbackGroups.load().flatMap(\.accountIDs).filter(accountBillsPerUse),
        )
    }

    /// What the account's own reading says about a target. A missing or stale Claude snapshot is
    /// "not proven", not "no room": the same verdict the target choice ranks by.
    func limitSwitchQuotaVerdict(_ accountID: AccountID) -> CockpitLimitSwitch.QuotaVerdict {
        // A subscription Claude Code refuses (payment past due) has no room, whatever its window reads (TC#165).
        if accountSubscriptionRefusal(accountID) != nil {
            return .exhausted
        }
        // An OpenCode account has no quota window the Cockpit could read. Its one honest reading is
        // the window its own last limit opened: a limited account is proven exhausted, every other
        // one is unproven and still tried (same verdict as its reserve rule, `openCodeTargetHasRoom`).
        if OpenCodeSessionSupport.isOpenCodeAccount(accountID) {
            let hasRoom = CockpitAccountFallbackGroups.openCodeTargetHasRoom(
                reservePercent: OpenCodeAccountsController.shared.account(accountID)?.workReservePercent,
                limited: OpenCodeFreeLimitState.limitedAccounts().contains(accountID.rawValue.uuidString),
            )
            return hasRoom ? .unconfirmed : .exhausted
        }
        // The user's policy may let the target use credits it already has, exactly as
        // `targetQuotaIsAvailable` admits it; the switch must not contradict that.
        let policy = CockpitAccountExhaustionFallbackPolicy.load(
            key: CockpitAccountExhaustionFallbackPolicy.globalKey,
        )
        if policy?.targetAccountID == accountID, policy?.allowsExistingCredits == true,
           CockpitAccountWorkReserve.creditsAvailable(usageController.state(for: accountID)) {
            return .room
        }
        let remaining = fallbackRemaining(accountID)
        if accountBillsPerUse(accountID) {
            // A per-use account has no window; only a refusal of its own start is evidence against it.
            return quotaRefusal(accountID) == nil && accountOutOfCredit(accountID) == nil ? .room : .exhausted
        }
        guard let remaining else { return .unconfirmed }
        return remaining > Double(fallbackReserve(accountID)) ? .room : .exhausted
    }

    /// The one startability rule, shared by the target choice and the pre-flight before the source stop.
    func limitSwitchCanStart(
        _ choice: CockpitLimitSwitch.Choice, session: WorkspaceSession,
    ) -> Bool {
        CockpitLimitSwitch.targetCanStart(
            changesAccount: choice.accountID != session.accountID,
            accountBlocked: CockpitAccountWorkReserve.shared.blocked[choice.accountID] != nil,
            accountAvailable: targetAccountIsAvailable(choice.accountID),
            quota: limitSwitchQuotaVerdict(choice.accountID),
            offersModel: Self.candidateModels(modelCatalogController.state(for: choice.accountID)).contains {
                $0.id == choice.model && $0.efforts.contains(choice.effort)
            },
            scopeAllows: CockpitGlobalStopPolicy.shared.workPermit() != nil
                && !CockpitScopeStopLatch.shared.blocks(session: session.id, project: session.projectID),
            billedPerUse: accountBillsPerUse(choice.accountID),
        )
    }

    /// When the worker on this tile reported: from its link, or, for a worker without one (an external
    /// agent's or a board start's; TC#46, DFC6249D and 98737D6F), from the reported receipt bound to the
    /// tile. A tile that another delegation still has open has not reported.
    func limitSwitchReportedAt(_ session: WorkspaceSession) -> Date? {
        if let link = CockpitWorkerLinks.shared.links[session.id] {
            return link.reported ? link.reportedAt ?? link.startedAt : nil
        }
        guard let observation = CockpitLeadHandbackObservation.snapshot else { return nil }
        let id = session.id.rawValue.uuidString
        func own(_ receipt: ExternalDelegationReceipt) -> Bool {
            receipt.sessionID?.caseInsensitiveCompare(id) == .orderedSame
        }
        guard !observation.receipts.contains(where: own) else { return nil }
        return observation.reportedReceipts.filter(own).compactMap { $0.report?.reportedAt }.max()
    }

    /// The one owed-work verdict of the limit pass and the group pass (`CockpitLimitSwitch.owesWork`). A
    /// correction the Cockpit relayed to a Codex worker is no own user turn, so its delivery counts as a
    /// prompt, and a tile in a turn, or whose goal the reserve paused mid-work, owes that work whatever
    /// its report says. Background work alone does not: a finished worker's CLI may still hold a shell. A
    /// delegation its durable record closed owes nothing, whatever followed (TC#296 slice 1).
    func limitSwitchOwesWork(_ session: WorkspaceSession, status: SessionStatus? = nil) -> Bool {
        guard !isReportedBoardIntake(session.id), !limitSwitchSkipsClosedDelegation(session) else { return false }
        switch status ?? sessionStatus(for: session) {
        case .working, .subagents: return true
        default: break
        }
        guard !CockpitAccountWorkReserve.shared.pausedAtReserve.contains(session.id) else { return true }
        return CockpitLimitSwitch.owesWork(
            inputWaiting: limitSwitchInputWaiting(session.id),
            reportedAt: limitSwitchReportedAt(session),
            lastPrompt: [
                ClaudeActivityMonitor.shared.latestUserTurn[session.id],
                orchestration?.liveSnapshots[session.id]?.lastUserTurnAt,
                CockpitWorkerLinks.shared.lastInputAt[session.id],
            ].compactMap(\.self).max(),
        )
    }

    /// True for a reported worker that owes nothing: an automatic switch leaves it on its account. Moving
    /// it only woke a finished CLI elsewhere, and with its worktree gone the move failed and left the tile
    /// as failed (TC#46). It closes through the existing closure; the log names the skip once, and it is
    /// asked again on every pass, so a later correction moves it.
    func limitSwitchLeavesFinishedWorker(_ session: WorkspaceSession) -> Bool {
        guard !limitSwitchOwesWork(session) else {
            CockpitLimitSwitch.leftFinished.remove(session.id)
            return false
        }
        if CockpitLimitSwitch.leftFinished.insert(session.id).inserted {
            let line = "limit switch \(session.id.rawValue.uuidString) skipped: reported worker owes no work"
            CockpitOrchestrationLog.logger.notice("\(line, privacy: .public)")
        }
        return true
    }

    /// Everything that must hold before the bulk path stops the source: no running migration, the
    /// caller's authorization, no user pause, no pending lead input and a target that can really start.
    /// A refusal leaves the source as it is, and the next pass decides on fresh data.
    func limitSwitchMayStopSource(
        _ session: WorkspaceSession, choice: CockpitLimitSwitch.Choice,
        authorize: @MainActor @Sendable () -> Bool,
    ) -> Bool {
        guard !CockpitClaudeMigration.isRunning, authorize(), !userPausedGoal(session) else { return false }
        // Pending lead input is a preflight deferral, before any transfer effect. An unconfirmed result
        // after entering the switch still consumes the episode: it must never be replayed blindly.
        guard (try? requireAccountTransferLeadInputClear(session)) != nil else { return false }
        guard limitSwitchCanStart(choice, session: session) else {
            // One line and one notice per episode: a refusal every 30 s must not stay silent.
            guard CockpitLimitSwitch.notifiesStartability(session.id, account: session.accountID) else { return false }
            let line = "limit switch \(session.id.rawValue.uuidString) deferred: target not startable "
                + "(\(choice.provider)/\(choice.model))"
            CockpitOrchestrationLog.logger.notice("\(line, privacy: .public)")
            postLimitSwitchNotice(
                session,
                failure: String(
                    localized: "Das Zielkonto kann diesen Wechsel nicht starten (Kontingent, Reserve oder Modell).",
                    bundle: .main,
                ),
                offersSwitch: false,
            )
            return false
        }
        return true
    }

    /// Proof that no member of `group` other than the source can take the session: each one is exhausted
    /// (`groupIsExhausted`) or its read catalog lacks what the session runs (TC#296: "OpenAi Zweit-Account"
    /// had 71 % but not the workers' model, so their group stayed undecided and never crossed to Claude).
    func limitSwitchGroupCannotCarry(
        _ group: CockpitAccountFallbackGroup, for session: WorkspaceSession, excluded: Set<AccountID>,
        candidates: [NewSessionTaskRequest.Candidate],
    ) -> Bool {
        let provider = limitSwitchProvider(session.accountID), coordinator = limitSwitchCoordinatorRuntime()
        return group.members.filter { $0.accountID != session.accountID }.allSatisfy { member in
            if let target = candidates.first(where: { $0.accountID == member.accountID }) {
                let choice = CockpitLimitSwitch.groupChoice(
                    sourceProvider: provider, sourceAccountID: session.accountID, model: session.model,
                    effort: session.reasoning.isEmpty ? nil : session.reasoning, override: member.override,
                    target: target, coordinator: coordinator, defaultModel: groupDefaultModel(member.accountID),
                )
                if CockpitLimitSwitch.lacksModel(model: session.model, offered: target.models, choice: choice) {
                    return true
                }
            }
            let alone = CockpitAccountFallbackGroup(members: [member], enabled: true)
            return groupIsExhausted(alone, for: session, excluded: excluded)
        }
    }

    /// Proof that no group of the chain can take the session. A member lacking the model counts only for a
    /// worker at its hard limit: an early (threshold) switch and a lead keep the former proof, so neither
    /// crosses providers sooner than before (TC#296).
    func limitSwitchChainCannotCarry(
        _ chain: [CockpitAccountFallbackGroup], for session: WorkspaceSession, excluded: Set<AccountID>,
        candidates: [NewSessionTaskRequest.Candidate], hardLimit: Bool,
    ) -> Bool {
        let workerAtLimit = hardLimit && isWorkerTile(session.id) && !isProjectLeadTile(session.id)
        return chain.allSatisfy { group in
            workerAtLimit
                ? limitSwitchGroupCannotCarry(group, for: session, excluded: excluded, candidates: candidates)
                : groupIsExhausted(group, for: session, excluded: excluded)
        }
    }

    /// A delegated worker, never a lead (TC#292), held on an account a fresh reading shows at 0 %
    /// (`CockpitLimitSwitch.strandsWorker`). The cheap checks come first: this runs per tile every pass.
    func limitSwitchStrandedWorker(_ session: WorkspaceSession, status: SessionStatus) -> Bool {
        guard CockpitLimitSwitch.strandedStatuses.contains(status) else { return false }
        return CockpitLimitSwitch.strandsWorker(
            status: status, remaining: fallbackRemaining(session.accountID),
            showsLimit: status == .waiting && CockpitLimitSwitch.showsLimitDialog(codexScreen(session)),
            hasCredits: CockpitAccountWorkReserve.creditsAvailable(usageController.state(for: session.accountID)),
        ) && !isProjectLeadTile(session.id) && isWorkerTile(session.id)
    }

    /// The live Codex screen of a running tile; nil for Claude or a tile without a process.
    func codexScreen(_ session: WorkspaceSession) -> String? {
        guard !session.isClaudeSession, let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle,
              lifecycle.isRunning else { return nil }
        return CodexScreenActivity.shared.screen(for: session.id, lifecycle: lifecycle)
    }
}

/// The TC#296 rules for a worker stranded at its account's limit, apart from the enum's body.
extension CockpitLimitSwitch {
    /// TC#296 (5.12.2026): a worker held by its provider's limit dialog ("Usage limit reached", "You're out of
    /// Codex messages") reads as waiting, one whose thread then fell to `systemError` as checking or
    /// unavailable. None of them is `.limited`, so five workers stood on exhausted accounts until the
    /// orchestrator had them moved by hand. A fresh reading at 0 % without Codex credits proves the limit;
    /// a waiting tile also needs the limit dialog on its screen, so a real open question is never moved.
    /// The caller adds that only a delegated worker, never a lead (TC#292), moves on it.
    nonisolated static func strandsWorker(
        status: SessionStatus, remaining: Double?, showsLimit: Bool, hasCredits: Bool,
    ) -> Bool {
        guard let remaining, remaining <= 0, !hasCredits else { return false }
        switch status {
        case .waiting: return showsLimit
        case .checking, .unavailable: return true
        default: return false
        }
    }

    nonisolated static let strandedStatuses: Set<SessionStatus> = [.waiting, .checking, .unavailable]

    /// The provider's limit dialog or notice anywhere on the screen: Codex's "Usage limit reached. You've
    /// reached your usage limit." and "You're out of Codex messages", and the notice "You've hit your usage
    /// limit". Asked only of a tile whose account already reads 0 %.
    nonisolated static func showsLimitDialog(_ screen: String?) -> Bool {
        guard let screen = screen?.lowercased().replacingOccurrences(of: "’", with: "'") else { return false }
        return ["usage limit reached", "reached your usage limit", "hit your usage limit", "out of codex messages"]
            .contains { screen.contains($0) }
    }

    /// A switch group member whose read catalog offers nothing this session can run cannot take it, however
    /// much quota it has; an empty (unread) catalog or a session without a model proves nothing.
    nonisolated static func lacksModel(
        model: String, offered: [NewSessionTaskRequest.Candidate.Model], choice: Choice?,
    ) -> Bool {
        !model.isEmpty && !offered.isEmpty && choice == nil
    }

    /// Until when an exhausted account waits: the latest reset among the windows it used up, since only
    /// then is every one of them free again. Nil while no window is used up or no reset lies ahead.
    nonisolated static func quotaReset(_ windows: [(used: Double, resetsAt: Date?)], now: Date) -> Date? {
        let spent = windows.filter { $0.used >= 100 }
        guard !spent.isEmpty, spent.allSatisfy({ ($0.resetsAt ?? .distantPast) > now }) else { return nil }
        return spent.compactMap(\.resetsAt).max()
    }
}
