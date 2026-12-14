public protocol CodexLaunchPlanning: Sendable {
    func makePlan(
        for request: CodexLaunchRequest,
        forceEnvironmentRefresh: Bool,
    ) async throws -> CodexLaunchPlan
}

public extension CodexLaunchPlanning {
    func makePlan(for request: CodexLaunchRequest) async throws -> CodexLaunchPlan {
        try await makePlan(for: request, forceEnvironmentRefresh: false)
    }
}
