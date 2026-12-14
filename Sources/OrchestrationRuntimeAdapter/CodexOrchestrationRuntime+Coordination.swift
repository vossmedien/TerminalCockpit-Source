import CodexAppServerProtocol
import CodexRuntime
import CoreDomain
import Foundation
import OrchestrationFeature

extension CodexOrchestrationRuntime {
    /// The caller has just validated the native resume against the selected permissions.
    func confirmCoordinationAttachment(
        _ context: OrchestrationSessionContext, stored: ThreadRecord, connection: OrchestrationConnection,
    ) async throws -> Bool {
        guard Self.isNativeSessionConfiguration(context), let configuration = context.backendConfiguration,
              let threadID = context.identity.threadID else { return false }
        let runtimeIdentifier = connection.endpoint.runtimeIdentifier
        let accountID = context.identity.accountID.rawValue.uuidString
        let sessionID = context.identity.sessionID.rawValue.uuidString
        if Self.statusString(stored.status) == "notLoaded"
            || Self.hasNativeCoordinationEvidence(context, runtimeIdentifier: runtimeIdentifier) {
            try await connection.server.recordCoordinationConfiguration(
                configuration: configuration, accountID: accountID, sessionID: sessionID, threadID: threadID,
                workingDirectory: context.workingDirectory, runtimeIdentifier: runtimeIdentifier,
            )
            return true
        }
        if connection.server.isPersistent {
            return try await connection.server.confirmsCoordinationConfiguration(
                configuration: configuration, accountID: accountID, sessionID: sessionID, threadID: threadID,
                workingDirectory: context.workingDirectory, runtimeIdentifier: runtimeIdentifier,
            )
        }
        return attachedContexts.values.contains { Self.hasBoundNativeCoordinationEvidence(context, stored: $0) }
    }

    /// Existing-only attachment never records proof from a request. A persistent writer needs
    /// its durable proof; a live nonpersistent writer needs this same actor's prior native proof.
    func confirmsExistingCoordinationAttachment(
        _ context: OrchestrationSessionContext, connection: OrchestrationConnection,
    ) async throws -> Bool {
        guard Self.isNativeSessionConfiguration(context), let configuration = context.backendConfiguration,
              let threadID = context.identity.threadID else { return false }
        if connection.server.isPersistent {
            return try await connection.server.confirmsCoordinationConfiguration(
                configuration: configuration, accountID: context.identity.accountID.rawValue.uuidString,
                sessionID: context.identity.sessionID.rawValue.uuidString, threadID: threadID,
                workingDirectory: context.workingDirectory, runtimeIdentifier: connection.endpoint.runtimeIdentifier,
            )
        }
        return attachedContexts.values.contains { Self.hasBoundNativeCoordinationEvidence(context, stored: $0) }
    }

    static func hasBoundNativeCoordinationEvidence(
        _ context: OrchestrationSessionContext, stored: OrchestrationSessionContext,
    ) -> Bool {
        isNativeSessionConfiguration(context) && context.identity == stored.identity
            && context.permissions == stored.permissions
            && context.workingDirectory.standardizedFileURL == stored.workingDirectory.standardizedFileURL
            && hasNativeCoordinationEvidence(stored, runtimeIdentifier: context.identity.runtimeIdentifier)
            && CodexConfigurationJSON.matches(stored.nativeCoordinationConfiguration, context.backendConfiguration)
    }

    /// A fresh start or this same writer's earlier validated attachment supplied the evidence.
    /// Requested configuration and a loaded thread's permission echo alone never qualify.
    static func hasNativeCoordinationEvidence(
        _ context: OrchestrationSessionContext, runtimeIdentifier: String,
    ) -> Bool {
        !runtimeIdentifier.isEmpty && isNativeSessionConfiguration(context)
            && context.identity.runtimeIdentifier == runtimeIdentifier
            && CodexConfigurationJSON.matches(context.nativeCoordinationConfiguration, context.backendConfiguration)
    }

    static func isNativeSessionConfiguration(_ context: OrchestrationSessionContext) -> Bool {
        guard let data = context.backendConfiguration,
              let config = try? backendConfiguration(data) else { return false }
        return config["mcp_servers.terminal_cockpit.enabled"] == .bool(true)
    }
}

extension CodexPermissionUpdate {
    static func context(
        _ current: OrchestrationSessionContext, permissions: SessionPermissionConfiguration,
        original: OrchestrationSessionContext? = nil, confirmation: ThreadSettingsUpdatedNotification? = nil,
    ) -> OrchestrationSessionContext {
        let configuration = confirmedNativeConfiguration(
            current, permissions: permissions, original: original, confirmation: confirmation,
        )
        return OrchestrationSessionContext(
            identity: current.identity, title: current.title, workingDirectory: current.workingDirectory,
            model: current.model, prefersConfiguredModelOnResume: current.prefersConfiguredModelOnResume,
            permissions: permissions, backendConfiguration: current.backendConfiguration,
            nativeCoordinationConfiguration: configuration,
            instructionSources: current.instructionSources, usesTerminalInput: current.usesTerminalInput,
        )
    }

    static func confirmedNativeConfiguration(
        _ current: OrchestrationSessionContext, permissions: SessionPermissionConfiguration,
        original: OrchestrationSessionContext?, confirmation: ThreadSettingsUpdatedNotification?,
    ) -> Data? {
        guard let original, let confirmation,
              original.identity == current.identity, original.model == current.model,
              original.permissions == current.permissions, original.workingDirectory == current.workingDirectory,
              CodexConfigurationJSON.matches(original.backendConfiguration, current.backendConfiguration),
              CodexOrchestrationRuntime.hasNativeCoordinationEvidence(
                  original, runtimeIdentifier: current.identity.runtimeIdentifier,
              ), confirms(confirmation, context: current, permissions: permissions)
        else { return nil }
        return original.nativeCoordinationConfiguration
    }
}
