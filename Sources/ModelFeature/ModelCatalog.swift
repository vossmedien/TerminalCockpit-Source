import CodexAPI
import CoreDomain
import Foundation

public struct ModelCatalogSnapshot: Codable, Equatable, Sendable {
    public let accountID: AccountID
    public let models: [CodexModelOption]
    public let fetchedAt: Date

    public init(accountID: AccountID, models: [CodexModelOption], fetchedAt: Date = Date()) {
        self.accountID = accountID
        self.models = models
        self.fetchedAt = fetchedAt
    }

    public var visibleModels: [CodexModelOption] {
        models.filter { !$0.hidden }
    }
}

public enum ModelCatalogState: Equatable, Sendable {
    case available(ModelCatalogSnapshot)
    case unavailable(String)
}

public protocol ModelRuntimeManaging: Sendable {
    func modelCatalog(accountID: AccountID, forceRefresh: Bool) async -> ModelCatalogState
}

/// One provider's model catalog. Each provider's adapter supplies its own; shared code only
/// asks the sources in turn and never names a provider.
public protocol ModelCatalogSource: Sendable {
    /// A local source reads a file on this Mac instead of asking a server. Reading is cheap, so
    /// it answers every request and a change shows at once; its catalogs are not kept or stored.
    var isLocal: Bool { get }

    /// The account's models, or nil when the account does not belong to this source.
    func models(accountID: AccountID) async throws -> [CodexModelOption]?
}

public extension ModelCatalogSource {
    var isLocal: Bool {
        false
    }
}

/// Keeps the last catalogs across launches so pickers have models before the first fetch.
public protocol ModelCatalogPersisting: Sendable {
    func load() async -> [ModelCatalogSnapshot]
    func save(_ snapshots: [ModelCatalogSnapshot]) async
}
