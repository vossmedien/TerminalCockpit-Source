import CoreDomain
import Foundation
import ModelFeature
import ProjectFeature
import SessionFeature

/// The fallback behind the quota spread (`quotaSpreadRoute`, TC#115), for when it has no candidate or its
/// choice fails the account's catalog: routine and demanding work then runs on Claude Opus. When no Claude
/// subscription account admits the class (fresh quota above its reserve, its group threshold and the
/// class minimum), the worker runs on Codex with the class effort instead of being declined or starting
/// into the limit (user finding 26.10.2026: "Kein Claude-Abokonto hat Kontingent frei" while "OpenAi
/// Vossmedien" had 83 %). API accounts start only when named; without an admitted OpenAI account Claude's
/// refusal stands.
struct CodexClassFallback: Equatable {
    let account: AccountID
    let selection: SessionModelSelection
    let note: String
}

extension WorkerTaskClassRouting {
    /// The Codex worker for a class Claude refused: an admitted OpenAI account with its own catalog default,
    /// the register's best-valued pair, only where the default's tier suffices for the class (Plus accounts
    /// default to the light `gpt-6-luna`); nil while Claude takes the class or no pair qualifies. Each account
    /// offers only its own default, so another account's strong default never runs on it.
    static func codexFallback(
        _ taskClass: DelegationTaskClass, claudeRefusal: String?, models: [RegistryModel],
        accounts: [RegistryAccount], catalogDefaults: [AccountID: String], learning: ModelCapabilityLearning,
        policy: WorkerModelPolicy, now: Date,
    ) -> WorkerModelChoice? {
        guard claudeRefusal != nil else { return nil }
        let paired = accounts.compactMap { account -> RegistryAccount? in
            guard let model = catalogDefaults[account.id], account.models.contains(model) else { return nil }
            return RegistryAccount(
                id: account.id, provider: account.provider, alias: account.alias, isAPI: account.isAPI,
                reservePercent: account.reservePercent, reserved: account.reserved, hasCredits: account.hasCredits,
                models: [model], windows: account.windows, switchThresholdPercent: account.switchThresholdPercent,
            )
        }
        let defaults = Set(paired.flatMap(\.models))
        let offered = models.filter { $0.provider == WorkerProvider.codex.rawValue && defaults.contains($0.id) }
        return WorkerModelSelector.choose(
            taskClass, models: offered, accounts: paired, learning: learning, policy: policy, now: now,
        ).choice
    }

    static func codexFallbackNote(
        _ taskClass: DelegationTaskClass, claudeRefusal: String, choice: WorkerModelChoice,
    ) -> String {
        let rest = choice.remaining.map { ", Rest \(Int($0)) %" } ?? ""
        return "Aufgabenklasse \(taskClass.rawValue): kein Claude-Abokonto nimmt sie an (\(claudeRefusal)); "
            + "Codex übernimmt mit \(choice.model.id)/\(choice.effort) auf \(choice.accountAlias)\(rest)."
    }
}

extension CockpitRootView {
    /// nil while a Claude account admits the class (`workerAccount`: binding, balancer, reserve, group
    /// threshold, class minimum) or no OpenAI account can take it; else the Codex account and model.
    func codexClassFallback(
        _ taskClass: DelegationTaskClass, parent: WorkspaceSession?, projectID: ProjectID?,
    ) -> CodexClassFallback? {
        let minimum = classAdmissionMinimum(taskClass)
        let claudeRefusal: String
        do {
            _ = try workerAccount(.claude, preferring: parent, projectID: projectID, minimum: minimum)
            return nil
        } catch {
            claudeRefusal = error.localizedDescription
        }
        guard let choice = codexClassChoice(
            taskClass, claudeRefusal: claudeRefusal, minimum: minimum, projectID: projectID, parent: parent,
        ) else { return nil }
        let note = WorkerTaskClassRouting.codexFallbackNote(taskClass, claudeRefusal: claudeRefusal, choice: choice)
        CockpitOrchestrationLog.logger.notice("\(note, privacy: .public)")
        return .init(
            account: choice.account, selection: .init(model: choice.model.id, reasoningEffort: choice.effort),
            note: note,
        )
    }

    /// The OpenAI subscription account and its catalog default for `taskClass`, among the accounts the
    /// binding permits with fresh quota over `minimum` (its reserve and switch threshold through the
    /// register); also the target of a running Claude session's move across providers.
    func codexClassChoice(
        _ taskClass: DelegationTaskClass, claudeRefusal: String, minimum: Int, projectID: ProjectID?,
        parent: WorkspaceSession?, excluding: Set<AccountID> = [],
    ) -> WorkerModelChoice? {
        let codex = WorkerProvider.codex.rawValue
        // A binding below the class minimum gives way here too (`CockpitDelegationAccountSelection`).
        let refusal = { (id: AccountID) in self.automaticAccountWorkRefusal(id, minimum: minimum) }
        let accounts = CockpitDelegationAccountSelection.admissionCandidates(
            automaticCandidates(registryAccounts()).filter { $0.provider == codex && !excluding.contains($0.id) },
            id: \.id, binding: automaticWorkerAccount(provider: codex, projectID: projectID, parent: parent),
            refusal: refusal,
        ).candidates.filter { refusal($0.id) == nil }
        var policy = CockpitModelRegistry.basePolicy
        policy.provider = codex
        let registry = CockpitModelRegistry.shared
        guard let choice = WorkerTaskClassRouting.codexFallback(
            taskClass, claudeRefusal: claudeRefusal, models: registry.registry.models, accounts: accounts,
            catalogDefaults: accounts.reduce(into: [:]) { $0[$1.id] = groupDefaultModel($1.id) },
            learning: registry.learning,
            policy: policy, now: Date(),
        ) else {
            let line = "class \(taskClass.rawValue): no codex fallback for \(claudeRefusal)"
            CockpitOrchestrationLog.logger.notice("\(line, privacy: .public)")
            return nil
        }
        return choice
    }
}
