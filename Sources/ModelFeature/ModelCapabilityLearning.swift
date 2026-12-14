import CoreDomain
import Foundation

/// One delegation's measured result: whether the lead accepted the worker's return (stage D5).
public struct DelegationAcceptanceOutcome: Codable, Equatable, Sendable {
    public let delegationID: String
    /// `RegistryModel.key`, e.g. `codex/gpt-6-sol`.
    public let modelKey: String
    public let taskClass: DelegationTaskClass
    public let accepted: Bool

    public init(delegationID: String, modelKey: String, taskClass: DelegationTaskClass, accepted: Bool) {
        self.delegationID = delegationID
        self.modelKey = modelKey
        self.taskClass = taskClass
        self.accepted = accepted
    }
}

/// Where D5's per-delegation acceptance comes from. The registry reads it on every refresh; until
/// D5 provides one, no outcome arrives and every model keeps its prior.
public protocol DelegationAcceptanceFeed: Sendable {
    func outcomes() async -> [DelegationAcceptanceOutcome]
}

/// Moves a model's tier from measured acceptance, conservatively: up one step after
/// `promoteAfter` accepted returns at a class that needs more than its tier with at most one
/// failure there, down one step after `demoteAfter` failures at classes its tier covers that
/// outnumber the accepted ones. Never more than one step from the prior; a move starts a new count.
public struct ModelCapabilityLearning: Codable, Equatable, Sendable {
    public struct Tally: Codable, Equatable, Sendable {
        public var accepted = 0
        public var failed = 0
    }

    public static let promoteAfter = 5
    public static let demoteAfter = 3
    static let rememberedIDs = 2000

    /// Per model key: the step from its prior (-1, 0, +1).
    public private(set) var steps: [String: Int] = [:]
    /// Per model key and whether the class needed more than the model's tier then ("above"/"within").
    public private(set) var tallies: [String: [String: Tally]] = [:]
    private var counted: [String] = []

    public init() {}

    public func tier(_ model: RegistryModel) -> ModelCapabilityTier {
        model.priorTier.moved(by: steps[model.key] ?? 0)
    }

    /// Counts each delegation once; returns the models whose tier moved.
    @discardableResult
    public mutating func apply(
        _ outcomes: [DelegationAcceptanceOutcome], models: [RegistryModel], policy: WorkerModelPolicy,
    ) -> [String] {
        let byKey = Dictionary(models.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        var moved: [String] = []
        for outcome in outcomes where !counted.contains(outcome.delegationID) {
            counted.append(outcome.delegationID)
            guard let model = byKey[outcome.modelKey] else { continue }
            let needed = WorkerModelSelector.requiredTier(outcome.taskClass, policy: policy)
            if record(outcome, above: needed > tier(model)) {
                moved.append(model.key)
            }
        }
        counted = Array(counted.suffix(Self.rememberedIDs))
        return moved
    }

    private mutating func record(_ outcome: DelegationAcceptanceOutcome, above: Bool) -> Bool {
        let bucket = above ? "above" : "within"
        var tally = tallies[outcome.modelKey]?[bucket] ?? Tally()
        if outcome.accepted {
            tally.accepted += 1
        } else {
            tally.failed += 1
        }
        tallies[outcome.modelKey, default: [:]][bucket] = tally
        let step = steps[outcome.modelKey] ?? 0
        let next: Int = if above, tally.accepted >= Self.promoteAfter, tally.failed <= 1 {
            min(step + 1, 1)
        } else if !above, tally.failed >= Self.demoteAfter, tally.failed > tally.accepted {
            max(step - 1, -1)
        } else {
            step
        }
        guard next != step else { return false }
        steps[outcome.modelKey] = next
        tallies[outcome.modelKey] = nil
        return true
    }
}
