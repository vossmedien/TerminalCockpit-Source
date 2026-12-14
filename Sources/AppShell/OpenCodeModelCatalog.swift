import CodexAPI
import CoreDomain
import Foundation
import ModelFeature
import OpenCodeAdapter

/// The OpenCode account's model catalog: every model the installed CLI reports (`opencode models`,
/// Zen and Go plan), so OpenCode is selectable like any other provider. The free-worker policy
/// stays separate (`OpenCodeFreeModels`); an empty live list falls back to the free catalog's
/// models with a recorded policy instead of showing nothing.
public struct OpenCodeModelCatalogSource: ModelCatalogSource {
    private let live: @Sendable (AccountID) async -> [OpenCodeLiveModel]
    private let free: @Sendable () async -> [FreeModelCatalogEntry]
    private let isAccount: @Sendable (AccountID) -> Bool

    public init() {
        self.init(
            free: { await OpenCodeFreeModels.shared.models },
            live: { account in await OpenCodeSessionSupport.modelCatalog(for: account).models() },
            isAccount: { OpenCodeSessionSupport.isOpenCodeAccount($0) },
        )
    }

    init(
        live: @escaping @Sendable () async -> [OpenCodeLiveModel],
        free: @escaping @Sendable () async -> [FreeModelCatalogEntry],
    ) {
        self.init(
            free: free, live: { _ in await live() },
            isAccount: { OpenCodeSessionSupport.isOpenCodeAccount($0) },
        )
    }

    init(
        free: @escaping @Sendable () async -> [FreeModelCatalogEntry],
        live: @escaping @Sendable (AccountID) async -> [OpenCodeLiveModel],
        isAccount: @escaping @Sendable (AccountID) -> Bool = { OpenCodeSessionSupport.isOpenCodeAccount($0) },
    ) {
        self.free = free
        self.live = live
        self.isAccount = isAccount
    }

    public var isLocal: Bool {
        true
    }

    /// OpenCode has no effort levels; its models accept the one "default" effort the CLI is launched
    /// with. The option must be in the catalog so central switches can validate the target effort.
    private static let reasoningOptions = [
        CodexReasoningOption(effort: OpenCodeSessionSupport.effort, description: "OpenCode default"),
    ]

    public func models(accountID: AccountID) async throws -> [CodexModelOption]? {
        guard isAccount(accountID) else { return nil }
        let live = await live(accountID)
        if !live.isEmpty {
            return live.enumerated().map { index, model in
                CodexModelOption(
                    id: model.qualifiedID, model: model.qualifiedID, displayName: model.displayName,
                    description: model.providerPrefix == "opencode-go" ? "OpenCode Go" : "OpenCode Zen",
                    hidden: false, isDefault: index == 0,
                    defaultReasoningEffort: OpenCodeSessionSupport.effort,
                    reasoningOptions: Self.reasoningOptions,
                )
            }
        }
        let entries = await FreeWorkerModelChoice.eligible(
            free(), taskClass: "mechanical", isCustomerProject: false,
        )
        return entries.enumerated().map { index, entry in
            CodexModelOption(
                id: entry.qualifiedID, model: entry.qualifiedID, displayName: entry.name,
                description: entry.dataPolicy.rawValue, hidden: false, isDefault: index == 0,
                defaultReasoningEffort: OpenCodeSessionSupport.effort,
                reasoningOptions: Self.reasoningOptions,
            )
        }
    }
}
