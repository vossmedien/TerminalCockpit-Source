import ClaudeCLIAdapter
import CodexAPI
import CoreDomain
import Foundation
import ModelFeature
import PersistenceAPI
import SessionFeature

/// Whether a worker's model belongs to its engine. On 06.10. a scheduled run started Codex with the
/// coordinator's `claude-opus-5-5` and failed only inside the turn (HTTP 400). Only a clearly
/// foreign model is refused before the start; an unknown name may be a newer model of the same
/// provider and still starts, as before. Ceiling: recognition by known Claude models and name
/// prefixes, not by each account's live catalog.
enum WorkerModelCompatibility {
    /// The provider a model clearly belongs to, or nil for a name that names none of them.
    static func provider(ofModel model: String) -> WorkerProvider? {
        let id = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if ClaudeModelOptions.isKnown(id) || id.hasPrefix("claude-") {
            return .claude
        }
        if OpenCodeSessionSupport.ownsModelID(id) {
            return .opencode
        }
        if id.hasPrefix("gemini-") {
            return .antigravity
        }
        if id.hasPrefix("deepseek") {
            return .deepseek
        }
        if ["gpt-", "codex-", "o1", "o3", "o4"].contains(where: id.hasPrefix) {
            return .codex
        }
        return nil
    }

    /// A message for the user when `model` clearly belongs to another provider, else nil.
    static func mismatch(provider: WorkerProvider, model: String) -> String? {
        guard let owner = Self.provider(ofModel: model), owner != provider else { return nil }
        // Antigravity (`agy models`) also offers hosted Claude variants alongside Gemini models (TC#297).
        if provider == .antigravity, owner == .claude {
            return nil
        }
        return String(
            localized: "\(model): Anbieter/Konto \(owner.title) oder Modell von \(provider.title) wählen. Kein Start.",
            bundle: .main,
        )
    }

    /// A scheduled worker's provider, from the most specific wish down: the execution's provider,
    /// its account's, its model's, the coordinator's own engine, the orchestrator account's. The
    /// orchestrator account alone once chose Codex for a coordinator running on Claude.
    static func scheduledProvider(
        explicit: String?, accountProvider: String?, model: String?,
        coordinator: OrchestrationCoordinatorProvider?, orchestratorAccountProvider: String?,
    ) -> String {
        let coordinatorProvider: String? = switch coordinator {
        case .claudeCode: WorkerProvider.claude.rawValue
        case .codex: WorkerProvider.codex.rawValue
        case .openCode: WorkerProvider.opencode.rawValue
        case nil: nil
        }
        return explicit ?? accountProvider ?? model.flatMap { provider(ofModel: $0)?.rawValue }
            ?? coordinatorProvider ?? orchestratorAccountProvider ?? WorkerProvider.codex.rawValue
    }

    /// The coordinator's model counts only for a worker of its own provider: a coordinator on
    /// Claude whose account setting still names a Codex account must not hand Codex a Claude model.
    static func coordinator(_ selection: OrchestrationModelSelection, serves provider: WorkerProvider) -> Bool {
        (selection.effectiveProvider == .claudeCode) == (provider == .claude)
            && mismatch(provider: provider, model: selection.model) == nil
    }

    /// Only an account of the worker's own usage provider lends its catalog; an xAI account runs
    /// through the Codex CLI too but offers only xAI models.
    static func catalogPeer(_ usage: AccountUsageProvider?, serves provider: WorkerProvider) -> Bool {
        CockpitRootView.candidateProvider(usage).id == provider.rawValue
    }

    /// Fails before any start or journal claim, never inside the native turn; no model, no check.
    static func require(provider: WorkerProvider, model: String?) throws {
        if let model, let message = mismatch(provider: provider, model: model) {
            throw NativeControlError(message)
        }
    }
}

extension CockpitRootView {
    func workerModel(
        for accountID: AccountID, project: PersistedProject, provider: WorkerProvider,
    ) async -> SessionModelSelection {
        // No class is known here, so no free model is chosen: every OpenCode start takes its model from
        // `openCodeWorkerSelection`, which applies the class rule (a class was once substituted here).
        if provider == .opencode {
            let placeholder = WorkerModelCompatibility.lastResortModel(.opencode)
            return .init(model: placeholder, reasoningEffort: OpenCodeSessionSupport.effort)
        }
        let coordinator = orchestration?.state.settings.modelStrategy.selection
        if orchestration?.state.settings.orchestratorAccountID == accountID, let coordinator,
           WorkerModelCompatibility.coordinator(coordinator, serves: provider) {
            return .init(model: coordinator.model, reasoningEffort: coordinator.reasoningEffort ?? "medium")
        }
        if let last = CockpitLastSessionSettings.load(for: project.id), last.accountID == accountID, !last.isClaude {
            return last.selection
        }
        await modelCatalogController.load(accountID: accountID)
        // Accounts of the same engine share its model names; their already loaded catalogs count.
        let peers = provider == .claude || provider == .antigravity ? [] : accountController.accounts.filter {
            $0.id != accountID && WorkerModelCompatibility.catalogPeer($0.usageProvider, serves: provider)
        }
        return WorkerModelCompatibility.fallbackSelection(
            provider: provider, catalogs: ([accountID] + peers.map(\.id)).map { modelCatalogController.state(for: $0) },
            coordinator: coordinator,
        )
    }
}

extension WorkerModelCompatibility {
    /// Each engine's default when no catalog and no setting names a model; the CLI still
    /// validates the name at start. Keep Codex's in step with its current default and DeepSeek's
    /// with the bundled `deepseek-models.json`.
    static func lastResortModel(_ provider: WorkerProvider) -> String {
        switch provider {
        case .codex: "gpt-5.5"
        case .deepseek: "deepseek-flash"
        case .claude: ClaudeModelOptions.defaultModel
        // A placeholder only: an OpenCode worker starts with a model the free catalog lists with a
        // recorded policy (`OpenCodeSessionSupport.requireFreeModel`), never with this name unchecked.
        case .opencode: OpenCodeSessionSupport.modelPrefix + "glm-5.3-flash-free"
        case .antigravity: AntigravityModelCatalog.defaultModel
        }
    }

    /// The first readable catalog's default (the worker's own account first), else the
    /// coordinator's model when it belongs to this engine, else the documented last resort.
    static func fallbackSelection(
        provider: WorkerProvider, catalogs: [ModelCatalogState?], coordinator: OrchestrationModelSelection?,
    ) -> SessionModelSelection {
        for catalog in catalogs {
            if case let .available(snapshot) = catalog,
               let model = snapshot.visibleModels.first(where: \.isDefault) ?? snapshot.visibleModels.first {
                return .init(model: model.model, reasoningEffort: workerEffort(for: model))
            }
        }
        if let coordinator, Self.coordinator(coordinator, serves: provider),
           mismatch(provider: provider, model: coordinator.model) == nil {
            return .init(model: coordinator.model, reasoningEffort: coordinator.reasoningEffort ?? "medium")
        }
        return .init(model: lastResortModel(provider), reasoningEffort: "medium")
    }

    /// Efforts from lowest to highest. Ceiling: a name outside this order (e.g. "minimal") counts
    /// as below medium; a new higher level must be added here.
    static let effortOrder = ClaudeEffort.allCases.map(\.rawValue)

    /// A worker never starts below medium only because its catalog's default is lower (a delegated
    /// gpt-6.1-sol worker ran on its catalog default low): a default of at least medium stays, else
    /// the lowest offered effort from medium up; a model without such options keeps its default.
    static func workerEffort(for model: CodexModelOption) -> String {
        func rank(_ effort: String) -> Int {
            effortOrder.firstIndex(of: effort) ?? -1
        }
        let medium = rank("medium")
        guard rank(model.defaultReasoningEffort) < medium else { return model.defaultReasoningEffort }
        return model.reasoningOptions.map(\.effort).filter { rank($0) >= medium }.min { rank($0) < rank($1) }
            ?? model.defaultReasoningEffort
    }

    /// A delegation's requested model and effort, confirmed in the worker account's catalog. An
    /// unconfirmed model or an effort the model does not offer declines the delegation; neither is
    /// silently replaced. Without a requested effort the worker's floor above applies.
    static func delegationSelection(
        model requested: String?, reasoning: String?, catalog: ModelCatalogState?,
    ) throws -> SessionModelSelection {
        let models: [CodexModelOption] = if case let .available(snapshot) = catalog {
            snapshot.visibleModels
        } else {
            []
        }
        let option = try delegationOption(requested, models: models)
        let offered = option.reasoningOptions.map(\.effort)
        let effort = reasoning ?? workerEffort(for: option)
        guard offered.contains(effort) || (reasoning == nil && offered.isEmpty) else {
            let model = option.model
            let correction = offered.isEmpty
                ? "reasoning_effort weglassen; das Modell bietet keine wählbaren Denkstufen."
                : "reasoning_effort auf einen dieser Werte setzen: " + offered.joined(separator: ", ") + "."
            throw WorkerUnavailable(reason: String(
                localized: "\(model) bietet Denkstufe \(effort) nicht an; \(correction) Nichts gestartet.",
                bundle: .main,
            ))
        }
        return .init(model: option.model, reasoningEffort: effort)
    }

    /// Exact identifiers win over labels. Case/label matching must identify one catalog entry;
    /// no punctuation rewriting, provider aliases or catalog from another account is consulted.
    private static func delegationOption(_ requested: String?, models: [CodexModelOption]) throws -> CodexModelOption {
        let matches: [CodexModelOption]
        if let requested {
            let exact = models.filter { $0.model == requested || $0.id == requested }
            matches = exact.isEmpty ? models.filter {
                [$0.model, $0.id, $0.displayName].contains { $0.lowercased() == requested.lowercased() }
            } : exact
        } else {
            matches = (models.first(where: \.isDefault) ?? models.first).map { [$0] } ?? []
        }
        if matches.count == 1, let option = matches.first {
            return option
        }
        let name = requested ?? "-"
        let problem = matches.isEmpty ? "nicht bestätigt" : "mehrdeutig"
        let choices = matches.isEmpty ? models : matches
        let correction = choices.isEmpty
            ? "Katalog für das gewählte Workerkonto laden/aktualisieren und erneut prüfen."
            : "model auf eine kanonische Modell-ID dieses Workerkontos setzen: " + choices.map {
                let efforts = $0.reasoningOptions.map(\.effort).joined(separator: ", ")
                return "\($0.model) (\($0.displayName); reasoning_effort: \(efforts.isEmpty ? "weglassen" : efforts))"
            }.joined(separator: "; ") + "."
        throw WorkerUnavailable(reason: String(
            localized: "Modell \(name) ist im Workerkatalog \(problem); \(correction) Nichts gestartet.", bundle: .main,
        ))
    }
}
