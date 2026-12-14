import CodexAPI
import CoreDomain
import Foundation

/// How much a model can carry, coarse on purpose: the first value is a prior from catalog metadata
/// (`ModelCapabilityPrior`), measured acceptance moves it (`ModelCapabilityLearning`).
public enum ModelCapabilityTier: Int, Codable, Comparable, Sendable, CaseIterable {
    case light = 1, standard, strong, top

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// One tier up or down, never past the ends.
    public func moved(by steps: Int) -> Self {
        Self(rawValue: min(max(rawValue + steps, Self.light.rawValue), Self.top.rawValue)) ?? self
    }
}

/// One model of one provider as the Cockpit last saw it in that provider's catalog (D1b).
public struct RegistryModel: Codable, Hashable, Sendable {
    /// The worker provider's raw name: `claude`, `codex`, `deepseek` or `opencode`.
    public let provider: String
    /// The ID the CLI accepts (`opencode/<id>` for OpenCode).
    public let id: String
    public var displayName: String
    public var contextWindow: Int?
    public var efforts: [String]
    public var defaultEffort: String?
    /// A free model costs no subscription quota; its data policy decides where it may run.
    public var isFree: Bool
    public var dataPolicy: ModelDataPolicy?
    public var priorTier: ModelCapabilityTier
    public var firstSeen: Date
    public var lastSeen: Date

    public init(
        provider: String, id: String, displayName: String, contextWindow: Int? = nil, efforts: [String] = [],
        defaultEffort: String? = nil, isFree: Bool = false, dataPolicy: ModelDataPolicy? = nil,
        priorTier: ModelCapabilityTier, seen: Date,
    ) {
        self.provider = provider
        self.id = id
        self.displayName = displayName
        self.contextWindow = contextWindow
        self.efforts = efforts
        self.defaultEffort = defaultEffort
        self.isFree = isFree
        self.dataPolicy = dataPolicy
        self.priorTier = priorTier
        firstSeen = seen
        lastSeen = seen
    }

    public var key: String {
        provider + "/" + id
    }

    /// A subscription or API account's catalog entry (`model/list`, Claude's `.claude.json`).
    public static func catalog(_ option: CodexModelOption, provider: String, seen: Date) -> Self {
        let efforts = option.reasoningOptions.map(\.effort)
        return .init(
            provider: provider, id: option.model, displayName: option.displayName,
            contextWindow: ModelCapabilityPrior.contextWindow(id: option.model),
            efforts: efforts, defaultEffort: option.defaultReasoningEffort,
            priorTier: ModelCapabilityPrior.tier(
                id: option.model, name: option.displayName, isDefault: option.isDefault, isFree: false,
            ),
            seen: seen,
        )
    }

    /// A free OpenCode model from its public catalog (D4).
    public static func free(_ entry: FreeModelCatalogEntry, provider: String, seen: Date) -> Self {
        .init(
            provider: provider, id: entry.qualifiedID, displayName: entry.name, contextWindow: entry.contextWindow,
            efforts: entry.reasoningEfforts, isFree: true, dataPolicy: entry.dataPolicy,
            priorTier: ModelCapabilityPrior.tier(id: entry.id, name: entry.name, isDefault: false, isFree: true),
            seen: seen,
        )
    }
}

/// Every model of every provider, built at runtime from the providers' catalogs and kept only as a
/// cache: a provider whose catalog answered replaces its models, one that did not keeps the last
/// seen ones. Nothing here names a model; the fixed D1 table is only the fallback when no catalog
/// was ever reachable.
public struct WorkerModelRegistry: Codable, Equatable, Sendable {
    public var models: [RegistryModel]
    public var refreshedAt: Date?

    public init(models: [RegistryModel] = [], refreshedAt: Date? = nil) {
        self.models = models
        self.refreshedAt = refreshedAt
    }

    /// `fresh` holds the models of the providers in `answered`; a model of such a provider that is
    /// missing now is gone, a known one keeps its first sighting.
    public func merged(fresh: [RegistryModel], answered: Set<String>, now: Date) -> Self {
        let previous = Dictionary(models.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        var merged = fresh.compactMap { model -> RegistryModel? in
            guard answered.contains(model.provider), seen.insert(model.key).inserted else { return nil }
            var updated = model
            updated.firstSeen = previous[model.key]?.firstSeen ?? now
            updated.lastSeen = now
            return updated
        }
        merged += models.filter { !answered.contains($0.provider) && seen.insert($0.key).inserted }
        merged.sort { $0.key < $1.key }
        return .init(models: merged, refreshedAt: answered.isEmpty ? refreshedAt : now)
    }

    /// "claude 5, codex 3, opencode 4".
    public var summary: String {
        Dictionary(grouping: models, by: \.provider).map { "\($0.key) \($0.value.count)" }.sorted()
            .joined(separator: ", ")
    }
}

/// What the register keeps between runs: a cache of the last catalogs and the learned tier steps.
public struct WorkerModelRegistryCache: Codable, Equatable, Sendable {
    public var registry: WorkerModelRegistry
    public var learning: ModelCapabilityLearning

    public init(registry: WorkerModelRegistry, learning: ModelCapabilityLearning) {
        self.registry = registry
        self.learning = learning
    }
}

/// The cache file, read and written off the main thread on its own actor.
public actor WorkerModelRegistryStore {
    private let file: URL

    public init(file: URL) {
        self.file = file
    }

    public func load() -> WorkerModelRegistryCache? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(WorkerModelRegistryCache.self, from: data)
    }

    public func save(_ cache: WorkerModelRegistryCache) {
        guard let data = try? JSONEncoder().encode(cache) else { return }
        try? FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true,
        )
        try? data.write(to: file, options: .atomic)
    }
}
