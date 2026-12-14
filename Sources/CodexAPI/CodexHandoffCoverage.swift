/// Facts about the source window, independent of the injected text. Unknown coverage stays nil.
public struct CodexHandoffCoverage: Equatable, Sendable {
    public let observedTurnCount: Int?
    public let hasEarlierTurns: Bool
    public let truncatedMessageCount: Int
    public let goalWasTruncated: Bool
    public let planWasTruncated: Bool

    public init(
        observedTurnCount: Int? = nil, hasEarlierTurns: Bool = false, truncatedMessageCount: Int = 0,
        goalWasTruncated: Bool = false, planWasTruncated: Bool = false,
    ) {
        self.observedTurnCount = observedTurnCount
        self.hasEarlierTurns = hasEarlierTurns
        self.truncatedMessageCount = truncatedMessageCount
        self.goalWasTruncated = goalWasTruncated
        self.planWasTruncated = planWasTruncated
    }
}
