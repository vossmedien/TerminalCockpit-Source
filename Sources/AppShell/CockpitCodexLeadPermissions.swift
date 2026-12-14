import CodexRuntime
import CoreDomain
import Foundation
import OrchestrationFeature

extension CockpitRootView {
    /// Delegation is a role instruction; native permissions remain the reviewed user choice.
    func codexLeadPermissions(_: SessionID, requested: SessionPermissionConfiguration, forCodex _: Bool = true)
        -> SessionPermissionConfiguration {
        requested
    }

    func requireCodexLeadPermissions(_ session: WorkspaceSession) throws {
        guard session.isClaudeSession || !isProjectLeadTile(session.id)
            ||
            CockpitPersistentTerminals.confirmsOriginal(session) else {
            throw NativeControlError(
                "Die native Originalverbindung dieses Projekt-Leads ist noch nicht bestätigt. "
                    + "Thread, Account und Goal bleiben erhalten.",
            )
        }
    }

    func requireCodexLeadNativeConfiguration(
        _ session: WorkspaceSession, context: OrchestrationSessionContext,
        check: @MainActor () throws -> Void,
    ) async throws {
        guard isProjectLeadTile(session.id) else { return }
        guard let controller = orchestration, let commands = sessionCommands, let threadID = session.threadID,
              Self.managedContextBindingMatches(context, expected: session, current: session, threadID: threadID),
              context.permissions == session.permissions,
              controller.currentContext(forSession: session.id) == context
        else { throw OrchestrationError.stale }
        try check()
        let configuration = try await commands.nativeRemoteSessionConfiguration(
            accountID: session.accountID, threadID: threadID, memory: session.memory,
        )
        try check()
        guard orchestration === controller, controller.currentContext(forSession: session.id) == context
        else { throw OrchestrationError.stale }
        guard CodexConfigurationJSON.matches(context.backendConfiguration, configuration),
              CodexConfigurationJSON.matches(context.nativeCoordinationConfiguration, configuration) else {
            throw Self.codexLeadConfigurationRestoreRequired
        }
    }

    static var codexLeadConfigurationRestoreRequired: NativeControlError {
        NativeControlError(
            "NATIVE_CONFIGURATION_RESTORE_REQUIRED: Die gewählte Toolkonfiguration ist für diese Laufzeit "
                + "nicht bestätigt. Berechtigungen wurden nicht geändert. Stoppe diese Originalsession "
                + "ausdrücklich und starte sie mit der gewählten Konfiguration erneut; Thread und Goal bleiben.",
        )
    }
}
