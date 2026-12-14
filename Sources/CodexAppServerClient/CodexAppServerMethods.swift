import CodexAppServerProtocol
import Foundation

public extension CodexAppServerClient {
    func listThreads(_ params: ThreadListParams = .init()) async throws -> ThreadListResult {
        try await request(method: "thread/list", params: params, as: ThreadListResult.self)
    }

    func readThread(
        id: String, includeTurns: Bool = false, timeout: Duration = .seconds(30),
    ) async throws -> ThreadReadResult {
        let params = ThreadReadParams(threadId: id, includeTurns: includeTurns)
        return try await request(method: "thread/read", params: params, as: ThreadReadResult.self, timeout: timeout)
    }

    func startThread(
        cwd: URL,
        model: String? = nil,
        ephemeral: Bool? = nil,
        developerInstructions: String? = nil,
        timeout: Duration = .seconds(30),
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws -> ThreadOperationResult {
        let params = ThreadStartParams(
            model: model, cwd: cwd.path, ephemeral: ephemeral, developerInstructions: developerInstructions,
        )
        return try await request(
            method: "thread/start",
            params: params,
            as: ThreadOperationResult.self,
            timeout: timeout, authorize: authorize,
        )
    }

    func resumeThread(
        id: String,
        model: String? = nil,
        cwd: URL? = nil,
        excludeTurns: Bool? = nil,
        initialTurnsPage: ThreadResumeInitialTurnsPageParams? = nil,
        approvalPolicy: String? = nil,
        sandbox: String? = nil,
        developerInstructions: String? = nil,
        config: [String: JSONValue]? = nil,
        timeout: Duration = .seconds(30),
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws -> ThreadOperationResult {
        let params = ThreadResumeParams(
            threadId: id,
            model: model,
            cwd: cwd?.path,
            excludeTurns: excludeTurns,
            initialTurnsPage: initialTurnsPage,
            approvalPolicy: approvalPolicy,
            sandbox: sandbox,
            developerInstructions: developerInstructions,
            config: config,
        )
        return try await request(
            method: "thread/resume",
            params: params,
            as: ThreadOperationResult.self,
            timeout: timeout, authorize: authorize,
        )
    }

    func injectItems(
        threadID: String,
        items: [JSONValue],
        timeout: Duration = .seconds(30),
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws {
        let params = ThreadInjectItemsParams(threadId: threadID, items: items)
        _ = try await request(
            method: "thread/inject_items",
            params: params,
            as: EmptyResult.self,
            timeout: timeout, authorize: authorize,
        )
    }

    func setThreadName(
        threadID: String,
        name: String,
        timeout: Duration = .seconds(30),
    ) async throws {
        let params = ThreadSetNameParams(threadId: threadID, name: name)
        _ = try await request(
            method: "thread/name/set",
            params: params,
            as: EmptyResult.self,
            timeout: timeout,
        )
    }

    func forkThread(
        id: String,
        cwd: URL? = nil,
        model: String? = nil,
        timeout: Duration = .seconds(30),
    ) async throws -> ThreadOperationResult {
        let params = ThreadForkParams(threadId: id, cwd: cwd?.path, model: model)
        return try await request(
            method: "thread/fork",
            params: params,
            as: ThreadOperationResult.self,
            timeout: timeout,
        )
    }

    func archiveThread(id: String, timeout: Duration = .seconds(30)) async throws {
        let params = ThreadArchiveParams(threadId: id)
        _ = try await request(
            method: "thread/archive",
            params: params,
            as: EmptyResult.self,
            timeout: timeout,
        )
    }

    func interruptActiveTurn(
        threadID: String, authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws -> Bool {
        guard let turnID = try await activeTurnIDs(threadID: threadID).first else {
            try Task.checkCancellation()
            try await authorize?()
            return false
        }
        try await interruptTurn(threadID: threadID, turnID: turnID, authorize: authorize)
        return true
    }

    func hasActiveTurn(threadID: String) async throws -> Bool {
        try await !activeTurnIDs(threadID: threadID).isEmpty
    }

    /// Only the newest turns, without their items: reading the whole thread of a long goal
    /// exceeds the 16 MB message limit.
    private func activeTurnIDs(threadID: String) async throws -> [String] {
        let page = try await listTurns(threadID: threadID, limit: 2, sortDirection: .descending, itemsView: .notLoaded)
        return page.data.filter { $0.status.stringValue == "inProgress" }.map(\.id)
    }

    func startTurn(threadID: String, text: String) async throws -> TurnStartResult {
        let params = TurnStartParams(threadId: threadID, input: [TextUserInput(text: text)])
        return try await request(method: "turn/start", params: params, as: TurnStartResult.self)
    }

    func interruptTurn(
        threadID: String, turnID: String, authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws {
        let params = TurnInterruptParams(threadId: threadID, turnId: turnID)
        _ = try await request(method: "turn/interrupt", params: params, as: EmptyResult.self, authorize: authorize)
    }

    func listModels(
        cursor: String? = nil,
        limit: Int? = nil,
        includeHidden: Bool = false,
    ) async throws -> ModelListResult {
        try await request(
            method: "model/list",
            params: ModelListParams(cursor: cursor, limit: limit, includeHidden: includeHidden),
            as: ModelListResult.self,
        )
    }

    func readAccount(refreshToken: Bool = false) async throws -> AccountReadResult {
        try await request(
            method: "account/read",
            params: AccountReadParams(refreshToken: refreshToken),
            as: AccountReadResult.self,
        )
    }

    func startBrowserLogin() async throws -> BrowserLoginResult {
        try await request(
            method: "account/login/start",
            params: BrowserLoginParams(),
            as: BrowserLoginResult.self,
        )
    }

    func startDeviceCodeLogin() async throws -> DeviceCodeLoginResult {
        try await request(
            method: "account/login/start",
            params: DeviceCodeLoginParams(),
            as: DeviceCodeLoginResult.self,
        )
    }

    func cancelAccountLogin(loginID: String) async throws -> CancelAccountLoginResult {
        try await request(
            method: "account/login/cancel",
            params: CancelAccountLoginParams(loginId: loginID),
            as: CancelAccountLoginResult.self,
        )
    }

    func logoutAccount() async throws {
        _ = try await request(
            method: "account/logout",
            params: EmptyParams(),
            as: EmptyResult.self,
        )
    }

    func waitForAccountLogin(
        loginID: String,
        timeout: Duration,
    ) async -> AccountLoginCompletedNotification? {
        guard let notification = await nextNotification(
            method: "account/login/completed",
            containing: loginID,
            timeout: timeout,
        ) else { return nil }
        return try? notification.params?.decode(AccountLoginCompletedNotification.self)
    }

    func readRateLimits(maxAge: TimeInterval = 300) async throws -> TimestampedRateLimits {
        let result = try await request(method: "account/rateLimits/read", as: AccountRateLimitsResult.self)
        return TimestampedRateLimits(
            value: result,
            source: "Codex app-server · account/rateLimits/read",
            maxAge: maxAge,
        )
    }

    func waitForRateLimitsUpdate(timeout: Duration) async -> Bool {
        await nextNotification(method: "account/rateLimits/updated", timeout: timeout) != nil
    }

    func readTokenUsage(maxAge: TimeInterval = 900) async throws -> TimestampedTokenUsage {
        let result = try await request(method: "account/usage/read", as: AccountTokenUsageResult.self)
        return TimestampedTokenUsage(
            value: result,
            source: "Codex app-server · account/usage/read",
            maxAge: maxAge,
        )
    }
}

private extension CodexAppServerClient {
    static func activeTurnID(_ value: JSONValue) -> String? {
        guard case let .object(fields) = value,
              case let .string(status) = fields["status"],
              status == "inProgress",
              case let .string(identifier) = fields["id"]
        else { return nil }
        return identifier
    }
}
