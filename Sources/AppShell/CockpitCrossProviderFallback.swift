import AccountFeature
import CockpitInboxFeature
import CodexAPI
import CoreDomain
import Foundation
import ModelFeature
import OrchestrationFeature
import SessionFeature

/// User decision 27.10.2026: a Claude session at its limit first follows its switch group as configured in
/// the account menu (its API members and members of another provider included, in the group's order, for
/// every session of the group). Only once every other member provably cannot take it, or outside any group,
/// a worker (or a lead allowed to) moves on across providers: to an OpenAI subscription account with quota
/// above its reserve and the class minimum, on that account's catalog default for the task class
/// (`codexClassChoice`), through the same runtime switch as every limit switch.
/// Lead direction 31.10.2026 (PS5ModBridge and bmos workers, two days on an empty OpenAI group): the same
/// holds from Codex to a Claude subscription account (`claudeLimitChoice`). DeepSeek, xAI and OpenCode stay.
enum CockpitCrossProviderFallback {
    /// What is known of one other group member when no member took the session.
    struct Member: Equatable {
        var excluded = false
        /// Signed in or its key stored; nil while unknown or unreadable.
        var ready: Bool?
        /// A confirmed fresh reading, nil without one.
        var remaining: Double?
        var reserve = 0
        /// The start admission refused it on a fresh reading (below the automatic minimum, spend limit);
        /// "Kontingent nicht frisch bestätigt" is no such refusal.
        var quotaRefused = false
        /// A provider restriction keeps it from this session for good (DeepSeek takes only DeepSeek work).
        var restricted = false
    }

    /// Workers move; a project lead only towards the provider leads run on (`projectLeadProvider`: they
    /// follow the coordinator's provider, and the lead binding follows a proven move). Other sessions keep
    /// today's switch.
    static func permits(sourceProvider: String, isWorker: Bool, isLead: Bool, leadProvider: WorkerProvider) -> Bool {
        switch sourceProvider {
        case WorkerProvider.claude.rawValue: isLead ? leadProvider == .codex : isWorker
        case WorkerProvider.codex.rawValue: isLead ? leadProvider == .claude : isWorker
        default: false
        }
    }

    /// Proof that a member cannot take the session: it left it, a confirmed reading at or below its reserve or
    /// refused by the start admission, a confirmed missing sign-in or key, or a provider restriction. An old
    /// or missing reading, its session limit or an unreadable catalog or key store is no proof: the group is
    /// then not exhausted, only undecided.
    static func cannotTake(_ member: Member) -> Bool {
        member.excluded || member.restricted || member.ready == false || member.quotaRefused
            || CockpitAccountFallbackGroups.reachedReserve(remaining: member.remaining, reserve: member.reserve)
    }

    /// An API key's state as proof: stored or missing; an unreadable key store proves nothing.
    static func keyReadiness(_ state: ClaudeAPIKeyState?) -> Bool? {
        switch state {
        case .stored?: true
        case .missing?: false
        case .unavailable?, nil: nil
        }
    }

    /// The class the target's default must serve: never below routine, so a light default (a Plus account's
    /// `gpt-6-luna`) never takes over Claude work; the class effort stays (mechanical and routine: medium).
    static func routeClass(_ taskClass: DelegationTaskClass?) -> DelegationTaskClass {
        taskClass == .demanding ? .demanding : .routine
    }

    /// Outside a group: accounts billed per use never take work. A session that may cross providers searches
    /// its own provider first and then moves through the class fallback, not onto the coordinator's runtime,
    /// which would skip the class minimum.
    static func ownSide(
        _ candidates: [NewSessionTaskRequest.Candidate], sourceProvider: String, crosses: Bool,
        billsPerUse: (AccountID) -> Bool,
    ) -> [NewSessionTaskRequest.Candidate] {
        candidates.filter { !billsPerUse($0.accountID) && (!crosses || $0.provider == sourceProvider) }
    }

    /// The Claude runtime for work moving over from Codex: the routing table's Opus for its class, on the
    /// model the admitted account offers. Haiku never takes over, like Luna in the other direction.
    static func claudeChoice(
        account: AccountID, alias: String, taskClass: DelegationTaskClass?,
        offered: [NewSessionTaskRequest.Candidate.Model],
    ) -> CockpitLimitSwitch.Choice? {
        guard let route = WorkerTaskClassRouting.table[.claude]?[routeClass(taskClass)],
              let model = route.models.first(where: { id in offered.contains { $0.id == id } }) else { return nil }
        return .init(
            provider: WorkerProvider.claude.rawValue, accountID: account, alias: alias, model: model,
            effort: route.effort,
        )
    }

    static func choice(_ model: WorkerModelChoice) -> CockpitLimitSwitch.Choice {
        .init(
            provider: WorkerProvider.codex.rawValue, accountID: model.account, alias: model.accountAlias,
            model: model.model.id, effort: model.effort,
        )
    }

    /// A lead runs on what a new lead starts with (`projectLeadSelection`) where the chosen
    /// account offers it; otherwise on the class choice.
    static func leadChoice(
        _ choice: CockpitLimitSwitch.Choice, configured: SessionModelSelection?,
        offered: [NewSessionTaskRequest.Candidate.Model],
    ) -> CockpitLimitSwitch.Choice {
        guard let configured, offered.contains(where: {
            $0.id == configured.model && $0.efforts.contains(configured.reasoningEffort)
        }) else { return choice }
        return .init(
            provider: choice.provider, accountID: choice.accountID, alias: choice.alias,
            model: configured.model, effort: configured.reasoningEffort,
        )
    }
}

/// A subscription (a Claude subscription, a ChatGPT login) has a quota window the start admission and the
/// work reserve read; an account billed per use (a Claude API account, an OpenAI API key, Amazon Bedrock or a
/// provider-managed key) has none to hold. DeepSeek and xAI are neither: their own rules apply.
enum CockpitAccountBilling: Equatable {
    case subscription, perUse

    /// `registryProvider` is `.codex` exactly for a profile whose `usageProvider` is `.codex` or unset.
    static func of(_ profile: ManagedAccountProfile) -> Self? {
        guard CockpitRootView.registryProvider(profile) == .codex else { return nil }
        return CockpitRootView.billsPerUse(profile.status) ? .perUse : .subscription
    }
}

extension CockpitRootView {
    func crossesProviders(_ session: WorkspaceSession) -> Bool {
        CockpitCrossProviderFallback.permits(
            sourceProvider: limitSwitchProvider(session.accountID), isWorker: isWorkerTile(session.id),
            isLead: isProjectLeadTile(session.id),
            leadProvider: Self.projectLeadProvider(orchestration?.state.settings.modelStrategy.selection),
        )
    }

    /// How the account bills (`CockpitAccountBilling`); nil for an unknown account.
    func accountBilling(_ account: AccountID) -> CockpitAccountBilling? {
        if let claude = ClaudeAccountsController.shared.account(account) {
            return claude.isAPI ? .perUse : .subscription
        }
        if AntigravityAccountsController.shared.account(account) != nil {
            return .subscription
        }
        return accountController.accounts.first { $0.id == account }.flatMap(CockpitAccountBilling.of)
    }

    /// A Claude API account, an OpenAI API key or provider-managed login: automatic work never runs there.
    func accountBillsPerUse(_ account: AccountID) -> Bool {
        accountBilling(account) == .perUse
    }

    /// An account whose provider can refuse work for an empty prepaid balance: one billed per use, or a
    /// DeepSeek API account (TC#70), which keeps its own billing class for automatic work.
    func accountHasCreditBalance(_ account: AccountID) -> Bool {
        accountBillsPerUse(account) || limitSwitchProvider(account) == WorkerProvider.deepseek.rawValue
    }

    /// True once every other member of the session's group provably cannot take it (`cannotTake`). A member
    /// billed per use without credit is as empty as one at its quota: only then may the switch cross providers.
    func groupIsExhausted(
        _ group: CockpitAccountFallbackGroup, for session: WorkspaceSession, excluded: Set<AccountID>,
    ) -> Bool {
        let deepSeek = WorkerProvider.deepseek.rawValue, source = limitSwitchProvider(session.accountID)
        return group.accountIDs.filter { $0 != session.accountID }.allSatisfy { id in
            let refused = CockpitAutomaticAccountSelection.releases(
                reserved: false, quotaRefusal: accountOutOfCredit(id) ?? quotaRefusal(id),
            )
            return CockpitCrossProviderFallback.cannotTake(.init(
                excluded: excluded.contains(id), ready: groupMemberReady(id), remaining: fallbackRemaining(id),
                reserve: fallbackReserve(id), quotaRefused: refused,
                restricted: limitSwitchProvider(id) == deepSeek && source != deepSeek,
            ))
        }
    }

    private func groupMemberReady(_ id: AccountID) -> Bool? {
        let claude = ClaudeAccountsController.shared
        if let account = claude.account(id) {
            guard account.isAPI else { return claude.isReady(id) }
            return CockpitCrossProviderFallback.keyReadiness(claude.apiKeyStates[id])
        }
        switch accountController.accounts.first(where: { $0.id == id })?.status {
        case .signedIn?, .providerManaged?: return true
        case .reauthenticationRequired?, nil: return false
        case .unavailable?: return nil
        }
    }

    /// The Codex target for a limited Claude session nothing on its own side can take; nil where it may not
    /// cross providers or no OpenAI subscription account admits its class (the existing notice then stands).
    func crossProviderLimitChoice(
        for session: WorkspaceSession, excluding: Set<AccountID>, candidates: [NewSessionTaskRequest.Candidate],
    ) -> CockpitLimitSwitch.Choice? {
        guard crossesProviders(session) else { return nil }
        let taskClass = workerTaskClass(session.id)
        let parent = CockpitWorkerLinks.shared.links[session.id].flatMap { link in
            workspaceSessions.first { $0.id == link.parent }
        }
        if limitSwitchProvider(session.accountID) == WorkerProvider.codex.rawValue {
            return claudeLimitChoice(
                for: session, taskClass: taskClass, parent: parent, excluding: excluding, candidates: candidates,
            )
        }
        guard let model = codexClassChoice(
            CockpitCrossProviderFallback.routeClass(taskClass), claudeRefusal: "Claude am Limit, Wechselgruppe leer",
            minimum: classAdmissionMinimum(taskClass), projectID: session.projectID, parent: parent,
            excluding: excluding,
        ) else { return nil }
        var choice = CockpitCrossProviderFallback.choice(model)
        if isProjectLeadTile(session.id) {
            choice = leadLimitChoice(
                choice, offered: Self.candidateModels(modelCatalogController.state(for: choice.accountID)),
            )
        }
        noteCrossProviderChoice(choice, session: session, taskClass: taskClass)
        return choice
    }

    /// The admitted Claude subscription account (`workerAccount`: binding, balancer, reserve, group threshold,
    /// class minimum; billed per use only where named, which a limit switch never does).
    private func claudeLimitChoice(
        for session: WorkspaceSession, taskClass: DelegationTaskClass?, parent: WorkspaceSession?,
        excluding: Set<AccountID>, candidates: [NewSessionTaskRequest.Candidate],
    ) -> CockpitLimitSwitch.Choice? {
        // Only accounts that can take the task are ranked, or a barred winner would hide the next one.
        let usable = candidates.filter { candidate in
            !excluding.contains(candidate.accountID) && !accountBillsPerUse(candidate.accountID)
                && CockpitCrossProviderFallback.claudeChoice(
                    account: candidate.accountID, alias: candidate.alias, taskClass: taskClass,
                    offered: candidate.models,
                ) != nil
        }
        guard let account = try? workerAccount(
            .claude, preferring: parent, projectID: session.projectID, excluding: session.id,
            minimum: classAdmissionMinimum(taskClass), among: Set(usable.map(\.accountID)),
        ), let target = usable.first(where: { $0.accountID == account }),
        var choice = CockpitCrossProviderFallback.claudeChoice(
            account: account, alias: target.alias, taskClass: taskClass, offered: target.models,
        ) else { return nil }
        if isProjectLeadTile(session.id) {
            choice = leadLimitChoice(choice, offered: target.models)
        }
        noteCrossProviderChoice(choice, session: session, taskClass: taskClass)
        return choice
    }

    private func noteCrossProviderChoice(
        _ choice: CockpitLimitSwitch.Choice, session: WorkspaceSession, taskClass: DelegationTaskClass?,
    ) {
        let line = "cross-provider limit switch \(session.id.rawValue.uuidString) class "
            + "\(taskClass?.rawValue ?? "none") to \(choice.alias) \(choice.model)/\(choice.effort)"
        CockpitOrchestrationLog.logger.notice("\(line, privacy: .public)")
    }

    func ungroupedLimitDecision(
        for session: WorkspaceSession, candidates: [NewSessionTaskRequest.Candidate], excluded: Set<AccountID>,
    ) -> CockpitLimitSwitch.Decision {
        let provider = limitSwitchProvider(session.accountID)
        let own = CockpitCrossProviderFallback.ownSide(
            candidates, sourceProvider: provider, crosses: crossesProviders(session),
            billsPerUse: { accountBillsPerUse($0) },
        )
        // The same startability rule as the pre-flight: a target it refuses is never chosen, so the
        // session cannot end up repeatedly deferred without a reason (2.11.2026).
        let canStart: (CockpitLimitSwitch.Choice) -> Bool = { limitSwitchCanStart($0, session: session) }
        let ownChoice = CockpitLimitSwitch.target(
            sourceProvider: provider, sourceAccountID: session.accountID,
            model: session.model, effort: session.reasoning.isEmpty ? nil : session.reasoning,
            candidates: own, remaining: limitSwitchRemaining(own),
            coordinator: limitSwitchCoordinatorRuntime(), excluding: excluded, canStart: canStart,
        )
        let crossChoice = ownChoice == nil
            ? crossProviderLimitChoice(for: session, excluding: excluded, candidates: candidates).flatMap {
                canStart($0) ? $0 : nil
            } : nil
        guard let choice = ownChoice ?? crossChoice else {
            // A target may only be temporarily unstartable (reserve released, catalog not loaded yet):
            // the episode stays open so the next pass decides again, and the notice is given once.
            return .init(
                choice: nil, undecided: true,
                gapReason: String(
                    localized: "Kein Ziel kann diesen Wechsel starten (Kontingent, Reserve oder Modell).",
                    bundle: .main,
                ),
            )
        }
        return .init(choice: choice)
    }
}
