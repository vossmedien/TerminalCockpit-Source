import CodexAPI
import CodexAppServerClient
import CodexAppServerProtocol
import CodexRuntime
import CoreDomain
import CryptoKit
import Foundation
import OSLog

extension AppServerSessionSource: CodexNativeQuestionConnecting, CodexNativeApprovalAnswering {
    private static let nativeQuestionLog = Logger(
        subsystem: "de.exampleorg.TerminalCockpit", category: "codex-native-questions",
    )

    public func startRemoteSession(
        connection: CodexNativeSessionConnection, workingDirectory: URL, model: String?, reasoningEffort: String?,
        permissions: SessionPermissionConfiguration, configuration: Data, developerInstructions: String?,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> CodexCreatedSession {
        guard !connectionIsStopping else { throw CancellationError() }
        let generation = connectionGeneration
        let live = try await makeNativeConnection(connection)
        do {
            let config = try await Self.nativeStartConfiguration(
                nativeQuestionConfiguration(configuration), model: model, reasoningEffort: reasoningEffort,
                autoCompactTokenLimit: connection.autoCompactTokenLimit, sessionID: connection.sessionID,
            )
            guard !connectionIsStopping, generation == connectionGeneration else { throw CancellationError() }
            let result = try await live.client.request(
                method: "thread/start",
                params: ThreadStartParams(
                    model: model, cwd: workingDirectory.path, developerInstructions: developerInstructions,
                    approvalPolicy: permissions.approvalPolicy.rawValue, sandbox: permissions.sandboxMode.rawValue,
                    // Match the existing CLI history contract; the 0.160.1 paginated default
                    // cannot hot-resume a newly started thread before its first source rollout.
                    config: config, historyMode: "legacy",
                ), as: ThreadOperationResult.self, authorize: authorize,
            )
            guard result.cwd == workingDirectory.path,
                  model == nil || result.model == model,
                  reasoningEffort == nil || result.reasoningEffort == reasoningEffort,
                  result.approvalPolicy?.stringValue == permissions.approvalPolicy.rawValue,
                  result.sandbox?.objectValue?["type"]?.stringValue == Self.sandboxType(permissions.sandboxMode)
            else { throw CodexAppServerError.invalidMessage("native_start_configuration_mismatch") }
            // Match remoteLaunch's existing fallback title. This native metadata write
            // materializes the new idle thread before the TUI can resume it, without a turn or Goal.
            _ = try await live.client.request(
                method: "thread/name/set", params: ThreadSetNameParams(
                    threadId: result.thread.id, name: result.thread.name ?? "Codex",
                ), as: EmptyResult.self, authorize: authorize,
            )
            guard !connectionIsStopping, generation == connectionGeneration else { throw CancellationError() }
            await live.bind(threadID: result.thread.id)
            guard !connectionIsStopping, generation == connectionGeneration else { throw CancellationError() }
            nativeQuestionConnections[result.thread.id] = live
            return try createdSession(result, nativeCoordinationStartup: Self.coordinationStartup(
                result, permissions: permissions, accountID: account.id, sessionID: connection.sessionID,
                configuration: configuration, applied: config, runtimeIdentifier: live.runtimeIdentifier,
            ))
        } catch {
            await live.stop()
            throw error
        }
    }

    /// Called only after this connection's thread/start request succeeded and its echoes were validated.
    static func coordinationStartup(
        _ result: ThreadOperationResult, permissions: SessionPermissionConfiguration = .restrictiveFallback,
        accountID: AccountID, sessionID: SessionID?, configuration: Data,
        applied: [String: JSONValue], runtimeIdentifier: String,
    ) throws -> CodexNativeCoordinationStartup? {
        let original = try JSONDecoder().decode([String: JSONValue].self, from: configuration)
        guard let sessionID, !runtimeIdentifier.isEmpty, !result.thread.id.isEmpty,
              result.approvalPolicy?.stringValue == permissions.approvalPolicy.rawValue,
              result.sandbox?.objectValue?["type"]?.stringValue == Self.sandboxType(permissions.sandboxMode),
              original["mcp_servers.terminal_cockpit.enabled"] == .bool(true),
              original.allSatisfy({ applied[$0.key] == $0.value }),
              Set(applied.keys).subtracting(original.keys).isSubset(of: [
                  "model_reasoning_effort", "model_context_window", "model_auto_compact_token_limit",
              ])
        else { return nil }
        return .init(
            accountID: accountID, sessionID: sessionID, threadID: result.thread.id,
            workingDirectory: URL(fileURLWithPath: result.cwd), configuration: configuration,
            runtimeIdentifier: runtimeIdentifier,
        )
    }

    /// Codex clamps the limit to 90 % of the model's window itself (`CodexCompactionLimit`).
    static func nativeStartConfiguration(
        _ base: [String: JSONValue], model: String?, reasoningEffort: String?, autoCompactTokenLimit: Int? = nil,
        sessionID: SessionID? = nil,
    ) -> [String: JSONValue] {
        var config = base
        // The account-wide helper cannot name the session that calls it. A new native thread can:
        // its own per-thread terminal_cockpit server gets the tile identity, so cockpit_report can
        // prove the sender instead of failing with SENDER_UNBOUND.
        if let sessionID, config["mcp_servers.terminal_cockpit.enabled"] == .bool(true) {
            config["mcp_servers.terminal_cockpit.env.TERMINAL_COCKPIT_SESSION_ID"] =
                .string(sessionID.rawValue.uuidString)
        }
        if let autoCompactTokenLimit, autoCompactTokenLimit > 0 {
            config[CodexCompactionLimit.configurationKey] = .number(Double(autoCompactTokenLimit))
        }
        if let reasoningEffort {
            config["model_reasoning_effort"] = .string(reasoningEffort)
        }
        if let contextWindow = CodexSolContextWindow.limit(for: model) {
            config["model_context_window"] = .number(Double(contextWindow))
        }
        return config
    }

    public func bindNativeQuestionSession(threadID: String, connection: CodexNativeSessionConnection) async throws {
        guard !connectionIsStopping else { throw CancellationError() }
        let generation = connectionGeneration
        if let existing = nativeQuestionConnections[threadID],
           existing.runtimeIdentifier == connection.runtimeIdentifier, await !existing.client.isTerminal {
            return
        }
        let context = "session \(String(describing: connection.sessionID)) thread \(threadID)"
        Self.nativeQuestionLog.notice(
            "native-question bind start context \(context, privacy: .private(mask: .hash))",
        )
        var live: NativeQuestionConnection?
        do {
            let candidate = try await makeNativeConnection(connection)
            live = candidate
            let thread = try await candidate.client.readThread(id: threadID).thread
            guard thread.id == threadID,
                  ["active", "idle"].contains(thread.status.objectValue?["type"]?.stringValue ?? "")
            else { throw CodexNativeQuestionBindingError.threadNotLoaded }
            // Only the same server's already loaded thread can be subscribed; never cold-resume
            // an embedded CLI's historical thread into a second runtime. A loaded thread keeps the
            // compaction limit it was started or configured with; resume config would be ignored here.
            _ = try await candidate.client.resumeThread(id: threadID, excludeTurns: true)
            guard !connectionIsStopping, generation == connectionGeneration else { throw CancellationError() }
            await candidate.bind(threadID: threadID)
            let previous = nativeQuestionConnections.updateValue(candidate, forKey: threadID)
            await previous?.stop()
            let event = "native-question bind success connection \(candidate.connectionID)"
            Self.nativeQuestionLog.notice(
                "\(event, privacy: .public) context \(context, privacy: .private(mask: .hash))",
            )
        } catch {
            await live?.stop()
            let connectionID = live?.connectionID ?? "none"
            let failure = Self.nativeQuestionBindingFailureCode(error)
            let event = "native-question bind failure code \(failure) connection \(connectionID)"
            Self.nativeQuestionLog.error(
                "\(event, privacy: .public) context \(context, privacy: .private(mask: .hash))",
            )
            throw error
        }
    }

    public func answerNativeAsyncQuestion(
        threadID: String, occurrenceID: String, connectionID: String, answer: String,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        guard let live = nativeQuestionConnections[threadID] else {
            throw CodexAppServerError.invalidMessage("native_question_connection_missing")
        }
        return try await live.answer(
            occurrenceID: occurrenceID, expectedConnectionID: connectionID, answer: answer, authorize: authorize,
        )
    }

    public func nativeAsyncQuestionEvents(threadID: String) async -> AsyncStream<CodexNativeWaitingSnapshot>? {
        await nativeQuestionConnections[threadID]?.questionEvents(threadID: threadID)
    }

    public func answerNativeApproval(
        threadID: String, occurrenceID: String, connectionID: String, allow: Bool,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> Bool {
        guard let live = nativeQuestionConnections[threadID] else {
            throw CodexAppServerError.invalidMessage("native_approval_connection_missing")
        }
        return try await live.answerApproval(
            occurrenceID: occurrenceID, expectedConnectionID: connectionID, allow: allow, authorize: authorize,
        )
    }

    private func makeNativeConnection(_ connection: CodexNativeSessionConnection) async throws
        -> NativeQuestionConnection {
        let args = connection.arguments
        guard args.count == 4, args[0] == "--remote", args[2] == "--remote-auth-token-env",
              let endpoint = URL(string: args[1]), let token = connection.environment[args[3]], !token.isEmpty,
              !connection.runtimeIdentifier.isEmpty else {
            throw CodexAppServerError.invalidMessage("native_question_connection_invalid")
        }
        let client = try await CodexAppServerClient.connectRemote(
            endpoint: endpoint, bearerToken: token,
            clientInfo: .init(name: "terminal-cockpit-questions", title: "Terminal Cockpit", version: "1"),
            capabilities: .init(experimentalApi: true),
        )
        do {
            try await validateHistoryAccount(client)
            return NativeQuestionConnection(client: client, runtimeIdentifier: connection.runtimeIdentifier)
        } catch { _ = await client.stop(); throw error }
    }

    static func sandboxType(_ mode: CodexSandboxMode) -> String {
        switch mode {
        case .readOnly: "readOnly"
        case .workspaceWrite: "workspaceWrite"
        case .fullAccess: "dangerFullAccess"
        }
    }

    private static func nativeQuestionBindingFailureCode(_ error: Error) -> String {
        switch error {
        case is CancellationError: "cancelled"
        case is CodexNativeQuestionBindingError: "thread_not_loaded"
        case CodexAppServerError.invalidMessage: "invalid_message"
        case CodexAppServerError.server: "server"
        case CodexAppServerError.requestTimedOut: "request_timed_out"
        case CodexAppServerError.requestCancelled: "request_cancelled"
        case CodexAppServerError.webSocketConnectionFailed: "websocket_connection_failed"
        case is CodexAppServerError: "app_server"
        default: "unexpected"
        }
    }
}

extension NativeQuestionConnection {
    static let approvalMethods: Set<String> = [
        "item/commandExecution/requestApproval", "item/fileChange/requestApproval", "item/permissions/requestApproval",
    ]
    static let observedMethods: Set<String> = approvalMethods.union([
        "item/tool/requestUserInput", "serverRequest/resolved", "item/started", "item/completed",
        "turn/started", "turn/completed", "turn/interrupted", "thread/closed",
    ])

    static func approvalResult(for request: LiveApprovalRequest, allow: Bool) -> JSONValue {
        guard request.approval.method == "item/permissions/requestApproval" else {
            return .object(["decision": .string(allow ? "accept" : "decline")])
        }
        return allow
            ? .object(["permissions": request.requestedPermissions ?? .object([:]), "scope": .string("turn")])
            : .object(["permissions": .object([:])])
    }

    func parseApproval(_ notification: AppServerNotification) -> LiveApprovalRequest? {
        guard let fields = notification.params?.objectValue, let threadID = fields["threadId"]?.stringValue,
              threadID == projection?.threadID, let turnID = fields["turnId"]?.stringValue, !turnID.isEmpty,
              let itemID = fields["itemId"]?.stringValue, !itemID.isEmpty else { return nil }
        let approvalID = fields["approvalId"]?.stringValue
        let canonical = [threadID, turnID, notification.method, itemID, approvalID ?? ""]
            .map { "\($0.utf8.count):" + $0 }.joined()
        let digest = SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
        let approval = CodexNativePendingApproval(
            occurrenceID: "codex-request|" + digest, threadID: threadID, turnID: turnID, itemID: itemID,
            approvalID: approvalID, method: notification.method,
            summary: Self.approvalSummary(method: notification.method, fields: fields), connectionID: connectionID,
        )
        return (notification: notification, approval: approval, requestedPermissions: fields["permissions"])
    }

    private static func approvalSummary(method: String, fields: [String: JSONValue]) -> String {
        let reason = fields["reason"]?.stringValue
        if method == "item/commandExecution/requestApproval" {
            let cmd = fields["command"]?.stringValue ?? ""
            let parts = [cmd.isEmpty ? nil : "command=\(cmd)", reason.map { "reason=\($0)" }].compactMap(\.self)
            return parts.isEmpty ? "Bash" : "Bash: " + parts.joined(separator: " | ")
        }
        return method == "item/fileChange/requestApproval"
            ? "FileChange: \(fields["grantRoot"]?.stringValue ?? reason ?? "Dateizugriff")"
            : "Permissions: \(reason ?? fields["cwd"]?.stringValue ?? "Berechtigungen")"
    }

    func clearApprovalsOnLifecycle(_ notification: AppServerNotification, object: [String: Any]) {
        guard object["threadId"] as? String == projection?.threadID else { return }
        if notification.method == "thread/closed" {
            (liveApprovalRequests, attemptedApprovals) = ([:], [])
            return Array(approvalWaiters.keys).forEach(resumeApprovalWaiters(for:))
        }
        guard ["turn/completed", "turn/interrupted"].contains(notification.method),
              let turnID = (object["turn"] as? [String: Any])?["id"] as? String ?? object["turnId"] as? String
        else { return }
        for key in liveApprovalRequests.filter({ $0.value.approval.turnID == turnID }).map(\.key) {
            liveApprovalRequests[key] = nil
            resumeApprovalWaiters(for: key)
        }
    }

    func waitForApprovalResolution(requestID: JSONRPCRequestID, timeout: Duration) async {
        guard liveApprovalRequests[requestID] != nil else { return }
        let deadline = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            await self?.resumeApprovalWaiters(for: requestID)
        }
        await withCheckedContinuation { cont in
            guard liveApprovalRequests[requestID] != nil else { cont.resume(); return }
            approvalWaiters[requestID, default: []].append(cont)
        }
        deadline.cancel()
    }
}
