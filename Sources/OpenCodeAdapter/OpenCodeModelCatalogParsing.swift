import CoreDomain
import Foundation

/// One model of the public models.dev catalog (`https://models.dev/api.json`), only the fields the
/// free filter reads.
struct ModelsDevModel: Decodable, Equatable {
    struct Cost: Decodable, Equatable {
        let input: Double?
        let output: Double?
    }

    struct Limit: Decodable, Equatable {
        let context: Int?
    }

    struct ReasoningOption: Decodable, Equatable {
        let type: String?
        let values: [String]?
    }

    let id: String
    let name: String?
    let cost: Cost?
    let limit: Limit?
    let status: String?
    let toolCall: Bool?
    let reasoningOptions: [ReasoningOption]?

    enum CodingKeys: String, CodingKey {
        case id, name, cost, limit, status
        case toolCall = "tool_call"
        case reasoningOptions = "reasoning_options"
    }

    /// Free means both prices are exactly zero; a missing price is not free. Deprecated models and
    /// models without tool calls cannot run a coding agent.
    var isFreeAgentModel: Bool {
        cost?.input == 0 && cost?.output == 0 && toolCall == true && status != "deprecated"
    }
}

/// The versioned, hand-maintained data policy table (`Resources/opencode-model-policies.json`).
public struct OpenCodeModelPolicies: Sendable, Equatable {
    public let version: Int
    public let policies: [String: ModelDataPolicy]

    public init(version: Int, policies: [String: ModelDataPolicy]) {
        self.version = version
        self.policies = policies
    }

    public func policy(for modelID: String) -> ModelDataPolicy {
        policies[modelID] ?? .unknown
    }

    public static func decode(_ data: Data) throws -> Self {
        struct File: Decodable {
            struct Entry: Decodable {
                let policy: ModelDataPolicy
            }

            let version: Int
            let policies: [String: Entry]
        }
        let file = try JSONDecoder().decode(File.self, from: data)
        return Self(version: file.version, policies: file.policies.mapValues(\.policy))
    }

    /// The table shipped with this build; an unreadable table blocks every model (fail closed).
    public static let bundled: Self = {
        guard let url = Bundle.module.url(forResource: "opencode-model-policies", withExtension: "json"),
              let data = try? Data(contentsOf: url), let table = try? decode(data)
        else { return Self(version: 0, policies: [:]) }
        return table
    }()
}

enum ModelsDevCatalog {
    static let url = URL(string: "https://models.dev/api.json")!
    static let provider = "opencode"

    /// The provider's free agent models, sorted by ID. Other providers are never read: their free
    /// tiers come with other terms (ADR 0039).
    static func freeModels(in data: Data) throws -> [ModelsDevModel] {
        struct Provider: Decodable {
            let models: [String: Lossy<ModelsDevModel>]
        }
        let root = try JSONDecoder().decode([String: Lossy<Provider>].self, from: data)
        guard let provider = root[provider]?.value else { return [] }
        return provider.models.values.compactMap(\.value).filter(\.isFreeAgentModel).sorted { $0.id < $1.id }
    }

    /// Merges a fetch into the known entries: first seen stays, last seen moves to `now`.
    static func merge(
        _ models: [ModelsDevModel], into known: [FreeModelCatalogEntry], policies: OpenCodeModelPolicies, now: Date,
    ) -> [FreeModelCatalogEntry] {
        var byID = Dictionary(known.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for model in models {
            byID[model.id] = FreeModelCatalogEntry(
                id: model.id, provider: provider, name: model.name ?? model.id,
                contextWindow: model.limit?.context ?? 0,
                reasoningEfforts: model.reasoningOptions?.first { $0.type == "effort" }?.values ?? [],
                dataPolicy: policies.policy(for: model.id), firstSeen: byID[model.id]?.firstSeen ?? now, lastSeen: now,
            )
        }
        return byID.values.sorted { $0.id < $1.id }
    }
}

/// One provider that does not decode leaves the others readable.
struct Lossy<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }
}
