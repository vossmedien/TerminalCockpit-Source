/// Experimental native-goal contract exposed by Codex app-server 0.162.1.
public enum ThreadGoalStatus: String, Codable, CaseIterable, Equatable, Sendable {
    case active
    case paused
    case blocked
    case usageLimited
    case budgetLimited
    case complete
}

/// Codex app-server does not infer user authorization when a mutation omits provenance.
public enum ThreadGoalMutationOrigin: String, Codable, CaseIterable, Equatable, Sendable {
    case user
    case automatic
}

public struct ThreadGoal: Codable, Equatable, Sendable {
    public let threadId: String
    public let objective: String
    public let status: ThreadGoalStatus
    public let tokenBudget: Int64?
    public let tokensUsed: Int64
    public let timeUsedSeconds: Int64
    public let createdAt: Int64
    public let updatedAt: Int64
}

public struct ThreadGoalGetParams: Codable, Equatable, Sendable {
    public let threadId: String

    public init(threadId: String) {
        self.threadId = threadId
    }
}

public struct ThreadGoalGetResult: Codable, Equatable, Sendable {
    public let goal: ThreadGoal?
}

/// Omits objective and budget so a status change preserves native goal accounting.
public struct ThreadGoalSetParams: Codable, Equatable, Sendable {
    public let threadId: String
    public let objective: String
    public let status: ThreadGoalStatus
    public let tokenBudget: Int64?

    public init(threadId: String, objective: String, status: ThreadGoalStatus, tokenBudget: Int64?) {
        self.threadId = threadId
        self.objective = objective
        self.status = status
        self.tokenBudget = tokenBudget
    }
}

public struct ThreadGoalStatusParams: Codable, Equatable, Sendable {
    public let threadId: String
    public let status: ThreadGoalStatus
    public let origin: ThreadGoalMutationOrigin

    public init(threadId: String, status: ThreadGoalStatus, origin: ThreadGoalMutationOrigin) {
        self.threadId = threadId
        self.status = status
        self.origin = origin
    }
}
