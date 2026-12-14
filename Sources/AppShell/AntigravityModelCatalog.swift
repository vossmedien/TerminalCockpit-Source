import AntigravityAdapter
import CodexAPI
import CoreDomain
import Foundation
import ModelFeature

/// Model catalog for Google AI / Antigravity CLI accounts (`agy models`), with shipped fallback
/// choices while offline or before the first probe completes.
public struct AntigravityModelCatalogSource: ModelCatalogSource {
    private let list: @Sendable (AccountID) async -> [AntigravityLiveModel]
    private let isAccount: @Sendable (AccountID) -> Bool

    public init() {
        self.init(
            list: { accountID in
                let home = await MainActor.run { AntigravityAccountsController.shared.isolatedHome(for: accountID) }
                return await Task.detached(priority: .utility) {
                    AntigravityCLIProbe.listModels(isolatedHome: home)
                }.value
            },
            isAccount: { AntigravitySessionSupport.isAntigravityAccount($0) },
        )
    }

    init(
        list: @escaping @Sendable (AccountID) async -> [AntigravityLiveModel],
        isAccount: @escaping @Sendable (AccountID) -> Bool,
    ) {
        self.list = list
        self.isAccount = isAccount
    }

    public var isLocal: Bool {
        true
    }

    private static let reasoningOptions: [CodexReasoningOption] = AntigravityLaunchPlanner.efforts.map { effort in
        CodexReasoningOption(effort: effort, description: "Antigravity \(effort)")
    }

    public func models(accountID: AccountID) async throws -> [CodexModelOption]? {
        guard isAccount(accountID) else { return nil }
        let live = await list(accountID)
        let entries = live.isEmpty ? AntigravityModelCatalog.fallbackLiveModels : live
        return entries.enumerated().map { index, model in
            CodexModelOption(
                id: model.id,
                model: model.id,
                displayName: model.displayName,
                description: "Google AI · Antigravity",
                hidden: false,
                isDefault: index == 0,
                defaultReasoningEffort: "high",
                reasoningOptions: Self.reasoningOptions,
            )
        }
    }
}

enum AntigravityModelCatalog {
    static let defaultModel = "gemini-4-neon-high"

    static let fallbackLiveModels: [AntigravityLiveModel] = [
        .init(id: "gemini-4-neon-high", displayName: "Gemini 4 Neon (High)"),
        .init(id: "gemini-4-neon-medium", displayName: "Gemini 4 Neon (Medium)"),
        .init(id: "gemini-4-carbon-high", displayName: "Gemini 4 Carbon (High)"),
        .init(id: "gemini-4-hydrogen-high", displayName: "Gemini 4 Hydrogen (High)"),
    ]

    static let fallbackChoices: [RuntimeModelChoice] = fallbackLiveModels.enumerated().map { index, model in
        RuntimeModelChoice(
            id: model.id,
            title: model.displayName,
            efforts: AntigravityLaunchPlanner.efforts,
            defaultEffort: "high",
            isDefault: index == 0,
        )
    }
}
