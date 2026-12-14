import Foundation

/// An existing native observation, never inferred from settings, launch parameters or a receipt.
public struct CompanionNativeTurnModel: Codable, Equatable, Sendable {
    public let binding: CompanionSessionBinding
    public let turnID: String
    public let workRevision: String
    public let source: String
    public let observedAt: Date
    public let model: String?
    public let reasoning: String?

    public init(
        binding: CompanionSessionBinding, turnID: String, workRevision: String,
        source: String, observedAt: Date, model: String?, reasoning: String?,
    ) {
        self.binding = binding
        self.turnID = turnID
        self.workRevision = workRevision
        self.source = source
        self.observedAt = observedAt
        self.model = model
        self.reasoning = reasoning
    }

    /// Same freshness ceiling as the existing native-work view; this grants no effect authority.
    public func isCurrent(
        for current: CompanionSessionBinding?, work: CompanionNativeWorkSnapshot?, now: Date = Date(),
    ) -> Bool {
        guard let current, let work, binding.matches(current, now: now),
              work.turnID == turnID, work.revision == workRevision,
              [turnID, workRevision, source].allSatisfy({ CompanionSessionBinding.validText($0, maximum: 512) }),
              observedAt.timeIntervalSince1970.isFinite, work.observedAt.timeIntervalSince1970.isFinite,
              observedAt <= now.addingTimeInterval(60), work.observedAt <= now.addingTimeInterval(60),
              now.timeIntervalSince(observedAt) <= 90, now.timeIntervalSince(work.observedAt) <= 90
        else { return false }
        return [model, reasoning].compactMap(\.self).allSatisfy {
            CompanionSessionBinding.validText($0, maximum: 200)
        }
    }
}
