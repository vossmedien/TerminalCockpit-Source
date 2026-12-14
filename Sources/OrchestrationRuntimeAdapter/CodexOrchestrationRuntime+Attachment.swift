import CodexAPI
import CodexAppServerClient
import CodexAppServerProtocol
import CoreDomain
import Foundation
import OrchestrationFeature

extension CodexOrchestrationRuntime {
    public func attach(
        context: OrchestrationSessionContext, existingRetainedOnly: Bool,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> OrchestrationSessionContext {
        guard existingRetainedOnly else { return try await attach(context: context, authorize: authorize) }
        let generation = try await authorizeAttachment(authorize)
        let accountID = context.identity.accountID
        guard let threadID = context.identity.threadID,
              let terminal = try await existingTerminalConnection(accountID: accountID),
              let connection = connections[accountID], Self.isNativeSessionConfiguration(context),
              context.identity.runtimeIdentifier == terminal.runtimeIdentifier,
              connection.endpoint.runtimeIdentifier == terminal.runtimeIdentifier,
              evaluationThreads[accountID] != threadID,
              !attachedContexts.keys.contains(where: {
                  $0.accountID == accountID && $0.threadID == threadID && $0.sessionID != context.identity.sessionID
              }) else { throw OrchestrationError.notManaged }
        let stored = try await connection.client.readThread(id: threadID, includeTurns: false).thread
        guard stored.id == threadID,
              Self.permitsRetainedCoordinationAttachment(status: Self.statusString(stored.status)),
              try await confirmsExistingCoordinationAttachment(context, connection: connection)
        else { throw OrchestrationError.permissionChanged }
        try await validateAccountForResume(connection, accountID: accountID)
        let resumed = try await resumeThreadForAttachment(
            context, stored: stored, connection: connection, authorize: authorize,
        )
        try await authorize()
        let attached = Self.attachedContext(
            context, resumed: resumed, runtimeIdentifier: terminal.runtimeIdentifier, configurationApplied: true,
        )
        return try installSleepSafeAttachment(attached, generation: generation, connection: connection)
    }

    static func permitsRetainedCoordinationAttachment(status: String?) -> Bool {
        // A loaded writer keeps systemError after a terminal provider failure. Rejoin the same
        // proven backend without overrides; this is neither an idle claim nor a goal/turn retry.
        // Keep aligned with SessionRestoreLoadedAttachment's loaded-writer admission.
        status == "idle" || status == "active" || status == "systemError"
    }

    func resumeThreadForAttachment(
        _ context: OrchestrationSessionContext, stored: ThreadRecord, connection: OrchestrationConnection,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> ThreadOperationResult {
        if context.nativeCoordinationConfiguration != nil,
           context.identity.runtimeIdentifier != connection.endpoint.runtimeIdentifier {
            throw OrchestrationError.permissionChanged
        }
        if Self.statusString(stored.status) == "notLoaded" {
            return try await resumeManagedThread(
                context,
                stored: stored,
                client: connection.client,
                authorize: authorize,
            )
        }
        // Only this session's retained or explicitly owned native generation may rejoin a loaded writer. Supplying
        // overrides here could rebuild an idle thread or interfere with an active goal.
        let ownedSessionScope = context.identity.accountID.rawValue.uuidString + "/"
            + context.identity.sessionID.rawValue.uuidString
        let ownedGeneration = persistenceScope == ownedSessionScope
            && ownedServers[context.identity.accountID]?.server === connection.server
        try SessionRestoreLoadedAttachment.require(
            ownedServer: connection.server.isPersistent || ownedGeneration,
            matchingRuntime: context.identity.runtimeIdentifier == connection.endpoint.runtimeIdentifier,
            matchingDirectory: canonical(stored.cwd) == canonical(context.workingDirectory.path),
            status: Self.statusString(stored.status),
        )
        let resumed = try await connection.client.resumeThread(id: stored.id, excludeTurns: true, authorize: authorize)
        try validateAttachment(resumed, context: context, selection: stored.model.map {
            .init(model: $0, reasoningEffort: stored.reasoningEffort)
        } ?? context.model, threadID: stored.id)
        return resumed
    }

    func resumeManagedThread(
        _ context: OrchestrationSessionContext, stored: ThreadRecord, client: CodexAppServerClient,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws -> ThreadOperationResult {
        let storedSelection = stored.model.map { OrchestrationModelSelection(
            model: $0, reasoningEffort: stored.reasoningEffort,
        ) }
        let selection = context.prefersConfiguredModelOnResume || Self.isCoordinationConfiguration(context)
            ? context.model ?? storedSelection
            : storedSelection ?? context.model
        let backendConfiguration = try Self.resumeConfiguration(context, selection: selection)
        let resumed = try await client.resumeThread(
            id: stored.id,
            model: selection?.model,
            cwd: context.workingDirectory.standardizedFileURL,
            excludeTurns: true,
            approvalPolicy: context.permissions.approvalPolicy.rawValue,
            sandbox: context.permissions.sandboxMode.rawValue,
            config: backendConfiguration, authorize: authorize,
        )
        try validateAttachment(resumed, context: context, selection: selection, threadID: stored.id)
        return resumed
    }

    /// The resume overrides: the stored configuration plus this resume's effort, Sol window and the
    /// context's compaction limit. Only sent to `thread/resume`, never compared as the configuration.
    static func resumeConfiguration(
        _ context: OrchestrationSessionContext, selection: OrchestrationModelSelection?,
    ) throws -> [String: JSONValue] {
        var configuration = try backendConfiguration(context.backendConfiguration) ?? [:]
        if let effort = selection?.reasoningEffort {
            configuration["model_reasoning_effort"] = .string(effort)
        }
        if let contextWindow = CodexSolContextWindow.limit(for: selection?.model) {
            configuration["model_context_window"] = .number(Double(contextWindow))
        }
        if let limit = context.autoCompactTokenLimit, limit > 0 {
            configuration[CodexCompactionLimit.configurationKey] = .number(Double(limit))
        }
        return configuration
    }

    func validateAttachment(
        _ resumed: ThreadOperationResult, context: OrchestrationSessionContext,
        selection: OrchestrationModelSelection?, threadID: String,
    ) throws {
        guard resumed.thread.id == threadID,
              canonical(resumed.cwd) == canonical(context.workingDirectory.path),
              selection.map({ resumed.model == $0.model }) ?? true,
              selection?.reasoningEffort.map({ resumed.reasoningEffort == $0 }) ?? true,
              resumed.approvalPolicy?.stringValue == context.permissions.approvalPolicy.rawValue,
              resumed.sandbox?.objectValue?["type"]?.stringValue
              == Self.sandboxResponseType(context.permissions.sandboxMode)
        else { throw OrchestrationError.permissionChanged }
    }

    static func attachedContext(
        _ context: OrchestrationSessionContext, resumed: ThreadOperationResult, runtimeIdentifier: String,
        configurationApplied: Bool = false,
    ) -> OrchestrationSessionContext {
        let identity = OrchestrationSessionIdentity(
            accountID: context.identity.accountID,
            projectID: context.identity.projectID,
            sessionID: context.identity.sessionID,
            threadID: resumed.thread.id,
            runtimeIdentifier: runtimeIdentifier,
        )
        var attached = OrchestrationSessionContext(
            identity: identity,
            title: context.title,
            workingDirectory: context.workingDirectory.standardizedFileURL,
            model: .init(model: resumed.model, reasoningEffort: resumed.reasoningEffort),
            permissions: context.permissions,
            backendConfiguration: context.backendConfiguration,
            nativeCoordinationConfiguration: configurationApplied && isNativeSessionConfiguration(context)
                ? context.backendConfiguration : nil,
            instructionSources: resumed.instructionSources,
        )
        attached.autoCompactTokenLimit = context.autoCompactTokenLimit
        return attached
    }

    static func isCoordinationConfiguration(_ context: OrchestrationSessionContext) -> Bool {
        guard context.permissions == .restrictiveFallback,
              let data = context.backendConfiguration,
              let config = try? backendConfiguration(data) else { return false }
        return config["mcp_servers.terminal_cockpit.enabled"] == .bool(true) && config["features.apps"] == .bool(false)
    }
}
