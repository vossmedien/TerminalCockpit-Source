import Foundation

/// An observing hint, never a native execution receipt or permission to change the parent model.
public struct DecisionDelegationRecommendation: Codable, Equatable, Sendable {
    /// The task class Jev sees (ADR 0040); `mechanical` was added later, so older records only
    /// carry routine, demanding or unknown and still decode.
    public enum ModelRequirement: String, Codable, Sendable {
        case mechanical, routine, demanding, unknown

        /// The delegation task class this need names; nil for unknown.
        public var taskClass: DelegationTaskClass? {
            DelegationTaskClass(rawValue: rawValue)
        }
    }

    public enum ContextDependency: String, Codable, Sendable {
        case independent, parentContext = "parent_context", unknown
    }

    public let decisionID: UUID
    public let modelRequirement: ModelRequirement
    public let contextDependency: ContextDependency
    /// Distribution sharpness, not probability that the recommendation is correct.
    public let confidence: Double

    public init?(record: DecisionRecord, minimumConfidence: Double) {
        guard record.site == .sessionState, record.mode != .off,
              let model = record.answers[DecisionCatalog.delegationModelRequirement.name],
              let context = record.answers[DecisionCatalog.delegationContextDependency.name],
              let requirement = model.choice.flatMap(ModelRequirement.init(rawValue:)),
              let dependency = context.choice.flatMap(ContextDependency.init(rawValue:)),
              model.confidence.isFinite, context.confidence.isFinite, minimumConfidence.isFinite,
              (0 ... 1).contains(model.confidence), (0 ... 1).contains(context.confidence),
              min(model.confidence, context.confidence) >= max(0, min(1, minimumConfidence))
        else { return nil }
        decisionID = record.id
        modelRequirement = requirement
        contextDependency = dependency
        confidence = min(model.confidence, context.confidence)
    }

    /// Only the task class, for a project-lead delegation: an uncertain context-dependency answer
    /// must not discard a confident class, it stays `unknown` instead.
    public init?(classOf record: DecisionRecord, minimumConfidence: Double) {
        if let both = Self(record: record, minimumConfidence: minimumConfidence) {
            self = both
            return
        }
        guard record.site == .sessionState, record.mode != .off,
              let model = record.answers[DecisionCatalog.delegationModelRequirement.name],
              let requirement = model.choice.flatMap(ModelRequirement.init(rawValue:)),
              model.confidence.isFinite, minimumConfidence.isFinite, (0 ... 1).contains(model.confidence),
              model.confidence >= max(0, min(1, minimumConfidence))
        else { return nil }
        decisionID = record.id
        modelRequirement = requirement
        contextDependency = .unknown
        confidence = model.confidence
    }
}
