import CodexAppServerProtocol
import Foundation

public extension CodexAppServerClient {
    func setGoalStatus(
        threadID: String, status: ThreadGoalStatus, origin: ThreadGoalMutationOrigin,
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws -> ThreadGoal? {
        let result = try await request(
            method: "thread/goal/set",
            params: ThreadGoalStatusParams(threadId: threadID, status: status, origin: origin),
            as: ThreadGoalGetResult.self,
            timeout: .seconds(15), authorize: authorize,
        )
        return result.goal
    }

    func setGoal(_ params: ThreadGoalSetParams) async throws -> ThreadGoal? {
        try await request(
            method: "thread/goal/set", params: params, as: ThreadGoalGetResult.self, timeout: .seconds(15),
        ).goal
    }

    /// Reads the experimental native goal without inferring one from thread text.
    func readGoal(
        threadID: String,
        timeout: Duration = .seconds(15),
    ) async throws -> ThreadGoal? {
        let result = try await request(
            method: "thread/goal/get",
            params: ThreadGoalGetParams(threadId: threadID),
            as: ThreadGoalGetResult.self,
            timeout: timeout,
        )
        return result.goal
    }

    func listTurns(
        threadID: String,
        cursor: String? = nil,
        limit: Int = 20,
        sortDirection: ThreadTurnsSortDirection = .descending,
        itemsView: ThreadTurnItemsView = .summary,
        timeout: Duration = .seconds(15),
    ) async throws -> ThreadTurnsListResult {
        let params = ThreadTurnsListParams(
            threadId: threadID,
            cursor: cursor,
            limit: limit,
            sortDirection: sortDirection,
            itemsView: itemsView,
        )
        return try await request(
            method: "thread/turns/list",
            params: params,
            as: ThreadTurnsListResult.self,
            timeout: timeout,
        )
    }

    func startTurn(
        _ params: TurnStartParams,
        timeout: Duration = .seconds(30),
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws -> TurnStartResult {
        try await request(
            method: "turn/start",
            params: params,
            as: TurnStartResult.self,
            timeout: timeout, authorize: authorize,
        )
    }

    func steerTurn(
        threadID: String,
        expectedTurnID: String,
        text: String,
        clientUserMessageID: String? = nil,
        timeout: Duration = .seconds(30),
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws -> TurnSteerResult {
        let params = TurnSteerParams(
            threadId: threadID,
            expectedTurnId: expectedTurnID,
            input: [TextUserInput(text: text)],
            clientUserMessageId: clientUserMessageID,
        )
        return try await request(
            method: "turn/steer",
            params: params,
            as: TurnSteerResult.self,
            timeout: timeout, authorize: authorize,
        )
    }
}
