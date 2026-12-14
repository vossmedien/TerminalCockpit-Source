import ClaudeCLIAdapter
import CodexAPI
import CoreDomain
import Foundation
import ModelFeature
import OrchestrationFeature

/// The models and effort levels a Claude tile can run, in the shape the coordinator's automatic
/// model choice already validates Codex models against.
enum ClaudeModelCatalog {
    static let provider = OrchestrationRuntimeSnapshot.claudeProvider
    /// Opus 5.5's own default; higher levels only earn their cost on measured hard work.
    static let defaultEffort = "medium"
    static let defaultModel = ClaudeModelOptions.defaultModel
    /// What the coordinator may choose; "ultracode" stays a choice made in a tile.
    static let coordinatorEfforts = ["low", "medium", "high", "xhigh", "max"]

    /// The offline list while an account's catalog loads or cannot be read.
    @MainActor static var fallbackChoices: [RuntimeModelChoice] {
        RuntimeProviderCatalog.models(from: options(ClaudeModelOptions.base))
    }

    static func options(_ models: [ClaudeModelOption]) -> [CodexModelOption] {
        let efforts = coordinatorEfforts.map { CodexReasoningOption(effort: $0, description: "") }
        return models.map { model in
            CodexModelOption(
                id: model.id, model: model.id, displayName: model.title, description: model.detail, hidden: false,
                isDefault: model.isDefault, defaultReasoningEffort: defaultEffort, reasoningOptions: efforts,
            )
        }
    }

    /// Whether Claude Code offers the model: listed in the account's catalog or a base model.
    static func contains(_ model: String, state: ModelCatalogState?) -> Bool {
        if case let .available(snapshot) = state, snapshot.models.contains(where: { $0.model == model }) {
            return true
        }
        return ClaudeModelOptions.isKnown(model)
    }
}

/// Claude accounts' catalogs: the account's `.claude.json`, read off the main thread on every
/// request, so an option Claude Code caches later appears when a picker next opens.
public struct ClaudeModelCatalogSource: ModelCatalogSource {
    public init() {}

    public var isLocal: Bool {
        true
    }

    public func models(accountID: AccountID) async throws -> [CodexModelOption]? {
        let claim: (isClaude: Bool, directory: URL?) = await MainActor.run {
            let accounts = ClaudeAccountsController.shared
            return (ClaudeSessionSupport.isClaude(accountID), accounts.configurationDirectory(for: accountID))
        }
        guard claim.isClaude else { return nil }
        let directory = claim.directory
        let models = await Task.detached(priority: .utility) {
            ClaudeModelOptions.read(configurationDirectory: directory)
        }.value
        return ClaudeModelCatalog.options(models)
    }
}
