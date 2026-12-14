import ClaudeCLIAdapter
import CodexAPI
import CoreDomain
import Foundation
import ModelFeature
import OrchestrationFeature

extension CockpitRootView {
    /// Every account that could start a worker now, checked like a worker launch: status, sign-in,
    /// work reserve and exhausted windows, constrained by this project's account intent when supplied.
    /// Missing usage is reported as unconfirmed, not as zero or full. Every
    /// provider's models and efforts come from the account's own catalog, never a fixed list.
    /// Accounts billed per use only where named (`accountID`) or listed in `perUseMembers` (the switch paths,
    /// `limitSwitchCandidates`). A provider that only runs when named (DeepSeek API, TC#73) appears only for
    /// its named account or provider; the switch paths (`switching`) keep their own rule that DeepSeek only
    /// takes over DeepSeek work (`CockpitLimitSwitch.target`, group failover), so it never takes other work.
    func newSessionTaskCandidates(
        projectID: ProjectID? = nil, provider requested: String? = nil, accountID: AccountID? = nil,
        parent: WorkspaceSession? = nil, perUseMembers apiMembers: Set<AccountID> = [], switching: Bool = false,
    ) async -> (
        candidates: [NewSessionTaskRequest.Candidate], unavailable: [String],
    ) {
        var candidates: [NewSessionTaskRequest.Candidate] = []
        var unavailable: [String] = []
        for account in accountController.accounts {
            let provider = Self.candidateProvider(account.usageProvider)
            let usage = usageController.state(for: account.id)
            if !switching, account.id != accountID, !AutomaticWorkerProviders.admits(provider.id, named: requested) {
                unavailable.append("\(provider.title)/\(account.alias): nur ausdrücklich gewählt (API-Abrechnung)")
            } else if !account.status.permitsSessionCreation {
                unavailable.append("\(provider.title)/\(account.alias): Account nicht startbereit")
            } else if let reason = perUseRefusal(account.id, named: accountID, members: apiMembers)
                ?? CockpitAccountWorkReserve.shared.blocked[account.id] ?? automaticAccountWorkRefusal(account.id) {
                unavailable.append("\(provider.title)/\(account.alias): \(reason)")
            } else if let reset = Self.exhaustedUntil(usage), !CockpitAccountWorkReserve.creditsAvailable(usage) {
                unavailable.append("\(provider.title)/\(account.alias): erschöpft bis \(reset.formatted())")
            } else {
                await modelCatalogController.load(accountID: account.id)
                let models = Self.candidateModels(modelCatalogController.state(for: account.id))
                guard !models.isEmpty else {
                    unavailable.append("\(provider.title)/\(account.alias): Modellkatalog nicht lesbar")
                    continue
                }
                candidates.append(.init(
                    provider: provider.id, accountID: account.id, alias: account.alias, models: models,
                    quota: CockpitAccountWorkReserve.remaining(usage)
                        .map { "Rest \(Int($0)) %" } ?? "Kontingent unbestätigt",
                ))
            }
        }
        await appendClaudeCandidates(to: &candidates, unavailable: &unavailable, apiMembers: apiMembers)
        applyCandidateBinding(
            &candidates, unavailable: &unavailable, projectID: projectID, requested: requested,
            accountID: accountID, parent: parent,
        )
        return (candidates, unavailable)
    }

    private func applyCandidateBinding(
        _ candidates: inout [NewSessionTaskRequest.Candidate], unavailable: inout [String],
        projectID: ProjectID?, requested: String?, accountID: AccountID?, parent: WorkspaceSession?,
    ) {
        guard projectID != nil || parent != nil else { return }
        let projectBinding = projectID.flatMap { CockpitProjectAccountBindingStore.accountID(for: $0) }
        let binding = accountID ?? projectBinding ?? automaticWorkerAccount(
            provider: requested, projectID: projectID, parent: parent,
        )
        candidates = boundCandidates(
            candidates, binding: binding, explicit: accountID != nil || projectBinding != nil,
        )
        if let binding, candidates.isEmpty {
            unavailable.append("Gewähltes Konto \(binding.rawValue.uuidString) nicht verfügbar; kein Kontoersatz.")
        }
    }

    /// The one candidate list of every automatic switch path (limit cycle and its offers, group failover, a
    /// sleeping session's switch): the members of enabled switch groups that bill per use included. The sleeping
    /// switch built its own list without them and so never reached such a member (review 27.10.2026).
    func limitSwitchCandidates(
        groups: [CockpitAccountFallbackGroup] = CockpitAccountFallbackGroups.load(),
    ) async -> [NewSessionTaskRequest.Candidate] {
        await newSessionTaskCandidates(
            perUseMembers: CockpitAccountFallbackGroups.switchMembers(groups), switching: true,
        ).candidates
    }

    /// An account billed per use starts only where named or listed in an enabled switch group.
    func perUseRefusal(_ id: AccountID, named: AccountID?, members: Set<AccountID>) -> String? {
        accountBillsPerUse(id) && id != named && !members.contains(id)
            ? "Abrechnung pro Nutzung, nur ausdrücklich gewählt" : nil
    }

    /// A bound account that cannot take work now gives way to an available one of its provider; an
    /// explicitly named account stays exact.
    private func boundCandidates(
        _ candidates: [NewSessionTaskRequest.Candidate], binding: AccountID?, explicit: Bool,
    ) -> [NewSessionTaskRequest.Candidate] {
        guard !explicit, let binding, !candidates.contains(where: { $0.accountID == binding }) else {
            return candidates.filter { CockpitAutomaticAccountSelection.permits($0.accountID, boundTo: binding) }
        }
        // Only a provider proven from the account itself; an unknown binding (an OpenCode account,
        // a removed account) keeps the exact binding and therefore no substitute.
        let provider = ClaudeAccountsController.shared.account(binding) != nil ? WorkerProvider.claude.rawValue
            : accountController.accounts.first {
                $0.id == binding && !OpenCodeSessionSupport.isOpenCodeAccount(binding)
            }
            .map { _ in limitSwitchProvider(binding) }
        guard let provider else {
            return candidates.filter { CockpitAutomaticAccountSelection.permits($0.accountID, boundTo: binding) }
        }
        return candidates.filter { $0.provider == provider }
    }

    /// Claude accounts use their own sign-in and `/usage` snapshot, never the Codex accounts' state. An API
    /// account is offered only as one of `apiMembers`, on its stored key; automatic work never picks it otherwise.
    private func appendClaudeCandidates(
        to candidates: inout [NewSessionTaskRequest.Candidate], unavailable: inout [String],
        apiMembers: Set<AccountID>,
    ) async {
        let claude = ClaudeAccountsController.shared
        // Statuses are empty until refreshed; an unknown sign-in is never offered as launchable.
        await claude.refreshStatuses()
        for account in claude.accounts {
            let usage = CockpitUsageBridge.shared.claude[account.id.rawValue.uuidString]
            let remaining = { (model: String) in Self.claudeRemaining(usage, model: model) }
            guard claude.isReady(account.id) == true, !account.isAPI || apiMembers.contains(account.id) else {
                unavailable.append("Claude/\(account.alias): Anmeldung nicht bestätigt")
                continue
            }
            if let reason = CockpitAccountWorkReserve.shared.blocked[account.id] {
                unavailable.append("Claude/\(account.alias): \(reason)")
                continue
            }
            if let reason = automaticAccountWorkRefusal(account.id) {
                unavailable.append("Claude/\(account.alias): \(reason)")
                continue
            }
            await modelCatalogController.load(accountID: account.id)
            let offered = Self.candidateModels(modelCatalogController.state(for: account.id))
            guard !offered.isEmpty else {
                unavailable.append("Claude/\(account.alias): Modellkatalog nicht lesbar")
                continue
            }
            // A model whose own week is used up (e.g. Fable) or down to the account's reserve is left
            // out; the others stay offered.
            let reserve = Double(account.workReservePercent ?? 0)
            let models = offered.filter { remaining($0.id).map { $0 > reserve } ?? true }
            guard !models.isEmpty else {
                unavailable.append("Claude/\(account.alias): Kontingent erschöpft")
                continue
            }
            candidates.append(.init(
                provider: WorkerProvider.claude.rawValue, accountID: account.id, alias: account.alias, models: models,
                quota: remaining("").map { "Rest \(Int($0)) %" } ?? "Kontingent unbestätigt",
            ))
        }
    }
}

extension CockpitRootView {
    /// The candidate's provider ID and title. xAI runs through the Codex CLI like DeepSeek, but stays
    /// its own provider so the assessor sees it apart and never takes an xAI account for itself.
    nonisolated static func candidateProvider(_ usage: AccountUsageProvider?) -> (id: String, title: String) {
        switch usage ?? .codex {
        case .codex: (WorkerProvider.codex.rawValue, WorkerProvider.codex.title)
        case .deepseek: (WorkerProvider.deepseek.rawValue, WorkerProvider.deepseek.title)
        case .xai: (RuntimeProviderID.xAI.rawValue, "xAI")
        }
    }

    /// The account catalog's visible models with exactly their own efforts. A model without any
    /// effort cannot be selected (a choice names one), so it is not offered.
    nonisolated static func candidateModels(_ state: ModelCatalogState?) -> [NewSessionTaskRequest.Candidate.Model] {
        guard case let .available(catalog) = state else { return [] }
        return catalog.visibleModels.compactMap { model in
            let efforts = model.reasoningOptions.map(\.effort).filter { !$0.isEmpty }
            return efforts.isEmpty ? nil : .init(id: model.model, efforts: efforts)
        }
    }

    /// A window whose reset has passed says nothing about now (status lines can be days old);
    /// a model with its own week (e.g. Fable) is also held by that week.
    nonisolated static func claudeRemaining(_ usage: ClaudeUsageSnapshot?, model: String, now: Date = Date())
        -> Double? {
        CockpitQuota.claudeRemaining(usage, model: model, now: now)
    }
}

/// The candidates an automatic request was assessed with, per intent, so a status retry re-sends
/// the identical assessment. Lives as long as the app run, like the sheet's draft.
@MainActor
enum CockpitNewSessionTaskOffers {
    static var offered: [UUID: (candidates: [NewSessionTaskRequest.Candidate], unavailable: [String])] = [:]
}
