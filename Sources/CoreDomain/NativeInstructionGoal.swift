import Foundation

/// Create-only contract for a native Goal in an existing bound Codex session.
public struct NativeInstructionGoalRequest: Codable, Equatable, Sendable {
    public let objectiveDigest: String

    public init(objectiveDigest: String) {
        self.objectiveDigest = objectiveDigest
    }
}

/// Observed native Goal state; proves neither causal create_goal execution nor Goal completion.
public struct NativeInstructionGoalObservation: Codable, Equatable, Sendable {
    public let objectiveDigest: String
    public let createdAt: Int64
    public let observedAt: Date

    public init(objectiveDigest: String, createdAt: Int64, observedAt: Date) {
        self.objectiveDigest = objectiveDigest
        self.createdAt = createdAt
        self.observedAt = observedAt
    }
}
