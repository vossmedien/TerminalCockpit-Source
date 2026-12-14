public struct OrchestrationNativeGoalUsage: Codable, Equatable, Sendable {
    public let tokenBudget: Int64?
    public let tokensUsed: Int64
    public let timeUsedSeconds: Int64

    public init(tokenBudget: Int64?, tokensUsed: Int64, timeUsedSeconds: Int64) {
        self.tokenBudget = tokenBudget
        self.tokensUsed = tokensUsed
        self.timeUsedSeconds = timeUsedSeconds
    }
}
