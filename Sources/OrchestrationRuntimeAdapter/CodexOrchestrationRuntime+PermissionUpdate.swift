import CodexAppServerClient
import CodexAppServerProtocol
import CoreDomain
import Foundation
import OrchestrationFeature

public extension CodexOrchestrationRuntime {
    /// Changes subsequent-turn permissions on this exact, already attached native writer.
    func updatePermissions(
        for context: OrchestrationSessionContext, to permissions: SessionPermissionConfiguration,
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws -> OrchestrationSessionContext {
        try await updateAttachedPermissions(for: context, to: permissions, authorize: authorize)
    }
}

extension CodexOrchestrationRuntime {
    func updateAttachedPermissions(
        for context: OrchestrationSessionContext, to permissions: SessionPermissionConfiguration,
        authorize: (@Sendable () async throws -> Void)?,
    ) async throws -> OrchestrationSessionContext {
        guard !context.usesTerminalInput else { throw OrchestrationError.permissionUpdateUnsupported }
        let generation = lifecycleGeneration
        guard !isShutDown, let threadID = context.identity.threadID, !threadID.isEmpty,
              attachedContexts[context.identity] == context,
              let connection = connections[context.identity.accountID]
        else { throw OrchestrationError.notManaged }
        let sandbox = try CodexPermissionUpdate.sandbox(permissions, directory: context.workingDirectory)
        let client = connection.client, profile = connection.profile
        let (pending, configurationConfirmed) = try await preparePermissionUpdate(
            context, permissions: permissions, connection: connection, generation: generation, authorize: authorize,
        )
        let updated = try await writeAttachedPermissions(
            pending, permissions: permissions, sandbox: sandbox, connection: connection,
            generation: generation, authorize: authorize,
        )
        try await requirePermissionBinding(
            pending, client: client, profile: profile, generation: generation, authorize: authorize,
        )
        guard CodexPermissionUpdate.confirms(updated, context: pending, permissions: permissions)
        else { throw OrchestrationError.stale }
        let replacement = CodexPermissionUpdate.context(
            pending, permissions: permissions, original: configurationConfirmed ? context : nil, confirmation: updated,
        )
        try await restorePermissionConfiguration(
            replacement, pending: pending, connection: connection, generation: generation, authorize: authorize,
        )
        attachedContexts[context.identity] = replacement
        return replacement
    }
}

private extension CodexOrchestrationRuntime {
    func preparePermissionUpdate(
        _ context: OrchestrationSessionContext, permissions: SessionPermissionConfiguration,
        connection: OrchestrationConnection, generation: UInt64,
        authorize: (@Sendable () async throws -> Void)?,
    ) async throws -> (OrchestrationSessionContext, Bool) {
        let client = connection.client, profile = connection.profile
        try await requirePermissionBinding(
            context, client: client, profile: profile, generation: generation, authorize: authorize,
        )
        let configurationConfirmed = try await confirmsExistingCoordinationAttachment(context, connection: connection)
        try await requirePermissionBinding(
            context, client: client, profile: profile, generation: generation, authorize: authorize,
        )
        // Invalidate before transport: a failed acknowledgement cannot leave an old role proof reusable.
        if permissions != context.permissions {
            try await connection.server.invalidateCoordinationConfiguration(
                runtimeIdentifier: context.identity.runtimeIdentifier,
            )
            try await requirePermissionBinding(
                context, client: client, profile: profile, generation: generation, authorize: authorize,
            )
        }
        let pending = permissions == context.permissions ? context
            : CodexPermissionUpdate.context(context, permissions: context.permissions)
        attachedContexts[context.identity] = pending
        return (pending, configurationConfirmed)
    }

    func writeAttachedPermissions(
        _ context: OrchestrationSessionContext, permissions: SessionPermissionConfiguration, sandbox: JSONValue,
        connection: OrchestrationConnection, generation: UInt64,
        authorize: (@Sendable () async throws -> Void)?,
    ) async throws -> ThreadSettingsUpdatedNotification {
        guard let threadID = context.identity.threadID else { throw OrchestrationError.notManaged }
        do {
            return try await connection.client.updateThreadSettings(
                id: threadID, model: nil, effort: nil,
                approvalPolicy: .string(permissions.approvalPolicy.rawValue), sandboxPolicy: sandbox,
                authorize: { [weak self] in
                    guard let self else { throw CancellationError() }
                    try await requirePermissionBinding(
                        context, client: connection.client, profile: connection.profile,
                        generation: generation, authorize: authorize,
                    )
                },
            )
        } catch let CodexAppServerError.server(code, _) where code == -32601 {
            throw OrchestrationError.permissionUpdateUnsupported
        }
    }

    func restorePermissionConfiguration(
        _ replacement: OrchestrationSessionContext, pending: OrchestrationSessionContext,
        connection: OrchestrationConnection, generation: UInt64,
        authorize: (@Sendable () async throws -> Void)?,
    ) async throws {
        guard let configuration = replacement.nativeCoordinationConfiguration,
              let threadID = pending.identity.threadID else { return }
        do {
            try await connection.server.recordCoordinationConfiguration(
                configuration: configuration, accountID: pending.identity.accountID.rawValue.uuidString,
                sessionID: pending.identity.sessionID.rawValue.uuidString, threadID: threadID,
                workingDirectory: pending.workingDirectory, runtimeIdentifier: pending.identity.runtimeIdentifier,
            )
            try await requirePermissionBinding(
                pending, client: connection.client, profile: connection.profile,
                generation: generation, authorize: authorize,
            )
        } catch {
            try? await connection.server.invalidateCoordinationConfiguration(
                runtimeIdentifier: pending.identity.runtimeIdentifier,
            )
            throw error
        }
    }

    func requirePermissionBinding(
        _ context: OrchestrationSessionContext, client: CodexAppServerClient,
        profile: CodexOrchestrationProfile, generation: UInt64,
        authorize: (@Sendable () async throws -> Void)?,
    ) async throws {
        try Task.checkCancellation()
        guard permissionBindingMatches(context, client: client, profile: profile, generation: generation)
        else { throw OrchestrationError.permissionChanged }
        let current = try await validatedProfile(context.identity.accountID)
        try await authorize?()
        try Task.checkCancellation()
        guard current == profile,
              permissionBindingMatches(context, client: client, profile: profile, generation: generation)
        else { throw OrchestrationError.permissionChanged }
    }

    func permissionBindingMatches(
        _ context: OrchestrationSessionContext, client: CodexAppServerClient,
        profile: CodexOrchestrationProfile, generation: UInt64,
    ) -> Bool {
        !isShutDown && lifecycleGeneration == generation && attachedContexts[context.identity] == context
            && connections[context.identity.accountID]?.client === client
            && connections[context.identity.accountID]?.profile == profile
            && connections[context.identity.accountID]?.endpoint.runtimeIdentifier == context.identity.runtimeIdentifier
    }
}

public extension IsolatedOrchestrationRuntime {
    func updatePermissions(
        for context: OrchestrationSessionContext, to permissions: SessionPermissionConfiguration,
        authorize: (@Sendable () async throws -> Void)? = nil,
    ) async throws -> OrchestrationSessionContext {
        let key = SessionKey(accountID: context.identity.accountID, sessionID: context.identity.sessionID)
        guard ownsPermissionWriter(context.identity), let runtime = sessions[key] else {
            throw OrchestrationError.notManaged
        }
        let updated = try await runtime.updateAttachedPermissions(
            for: context, to: permissions,
            authorize: { [weak self] in
                guard let self else { throw CancellationError() }
                try await authorizeIsolatedPermissionWriter(context.identity, runtime: runtime, authorize: authorize)
            },
        )
        try requireIsolatedPermissionWriter(context.identity, runtime: runtime)
        return updated
    }
}

private extension IsolatedOrchestrationRuntime {
    func authorizeIsolatedPermissionWriter(
        _ identity: OrchestrationSessionIdentity, runtime: CodexOrchestrationRuntime,
        authorize: (@Sendable () async throws -> Void)?,
    ) async throws {
        try requireIsolatedPermissionWriter(identity, runtime: runtime)
        try await authorize?()
        try requireIsolatedPermissionWriter(identity, runtime: runtime)
    }

    func requireIsolatedPermissionWriter(
        _ identity: OrchestrationSessionIdentity, runtime: CodexOrchestrationRuntime,
    ) throws {
        try Task.checkCancellation()
        guard ownsPermissionWriter(identity), sessions[key(for: identity)] === runtime
        else { throw OrchestrationError.permissionChanged }
    }
}

extension IsolatedOrchestrationRuntime {
    func key(for identity: OrchestrationSessionIdentity) -> SessionKey {
        .init(accountID: identity.accountID, sessionID: identity.sessionID)
    }
}

enum CodexPermissionUpdate {
    static func confirms(
        _ update: ThreadSettingsUpdatedNotification, context: OrchestrationSessionContext,
        permissions: SessionPermissionConfiguration,
    ) -> Bool {
        update.threadId == context.identity.threadID
            && confirms(update.threadSettings, permissions: permissions, directory: context.workingDirectory)
            && (context.model.map { update.threadSettings.model == $0.model
                    && update.threadSettings.effort == $0.reasoningEffort
            } ?? true)
    }

    static func sandbox(_ permissions: SessionPermissionConfiguration, directory: URL) throws -> JSONValue {
        guard directory.isFileURL, directory.path.hasPrefix("/"), !directory.path.contains("\0") else {
            throw OrchestrationError.permissionChanged
        }
        let type = CodexOrchestrationRuntime.sandboxResponseType(permissions.sandboxMode)
        var fields: [String: JSONValue] = ["type": .string(type)]
        if permissions.sandboxMode == .workspaceWrite {
            fields["writableRoots"] = .array([.string(directory.standardizedFileURL.path)])
        }
        return .object(fields)
    }

    static func confirms(
        _ settings: ThreadSettings, permissions: SessionPermissionConfiguration, directory: URL,
    ) -> Bool {
        guard settings.approvalPolicy == .string(permissions.approvalPolicy.rawValue),
              let sandbox = settings.sandboxPolicy?.objectValue,
              sandbox["type"] == .string(CodexOrchestrationRuntime.sandboxResponseType(permissions.sandboxMode))
        else { return false }
        let allowed: Set<String>
        switch permissions.sandboxMode {
        case .fullAccess: allowed = ["type"]
        case .readOnly: allowed = ["type", "networkAccess"]
        case .workspaceWrite:
            allowed = ["type", "networkAccess", "writableRoots", "excludeSlashTmp", "excludeTmpdirEnvVar"]
            // Native 0.162.1 omits the implicit, already bound cwd from writableRoots.
            guard sandbox["writableRoots"] == .array([])
                || sandbox["writableRoots"] == .array([.string(directory.standardizedFileURL.path)])
            else { return false }
        }
        guard Set(sandbox.keys).isSubset(of: allowed) else { return false }
        for field in ["networkAccess", "excludeSlashTmp", "excludeTmpdirEnvVar"] {
            if let value = sandbox[field], value != .bool(false) {
                return false
            }
        }
        return true
    }
}
