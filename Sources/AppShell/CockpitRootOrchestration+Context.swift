import CodexAPI
import CodexRuntime
import CoreDomain
import OrchestrationFeature
import SessionFeature
import SwiftUI

extension CockpitRootView {
    func managedRestoreConnection(
        for session: WorkspaceSession, connector: any OrchestrationSessionConnecting,
    ) async throws -> OrchestrationTerminalConnection {
        do {
            return try await connector.terminalConnection(
                accountID: session.accountID, sessionID: session.id,
                historyAccountID: session.effectiveHistoryAccountID,
            )
        } catch OrchestrationError.permissionChanged {
            throw NativeControlError("NATIVE_RESTORE_PROFILE_CHANGED: Account- und Laufzeitbindung prüfen.")
        }
    }

    func managedRestoreContext(
        for session: WorkspaceSession, threadID: String, connection: OrchestrationTerminalConnection,
        permissions: SessionPermissionConfiguration, connector: any OrchestrationSessionConnecting,
        commands: SessionCommandCoordinator,
        authorize: (@MainActor @Sendable () throws -> Void)? = nil,
    ) async throws -> OrchestrationSessionContext {
        do {
            return try await orchestrationContext(
                for: session, threadID: threadID, runtimeIdentifier: connection.runtimeIdentifier,
                permissions: permissions, connector: connector, commands: commands,
                authorize: authorize,
            )
        } catch OrchestrationError.permissionChanged {
            throw NativeControlError("NATIVE_RESTORE_THREAD_CHANGED: Threadbindung prüfen.")
        }
    }

    func registerManagedContext(
        _ context: OrchestrationSessionContext,
        session: WorkspaceSession,
        threadID: String,
        selecting: Bool,
        controller: OrchestrationController,
        stillCurrent: () -> Bool = { true },
    ) async {
        func isCurrent() -> Bool {
            stillCurrent() && orchestration === controller && workspaceSessions.contains {
                Self.managedContextBindingMatches(context, expected: session, current: $0, threadID: threadID)
            }
        }
        guard isCurrent() else { return }
        await controller.restoreOrphanedTasks(for: session.id)
        guard isCurrent() else { return }
        // The same Cockpit session keeps its task when its thread moved to another account.
        if let task = controller.state.tasks.first(where: {
            !$0.isArchived && ($0.responsibleSession?.sessionID == session.id
                || ($0.responsibleSession?.accountID == session.accountID
                    && $0.responsibleSession?.threadID == threadID))
        }) {
            await controller.reassign(task.id, to: context, select: selecting)
        } else if selecting, !controller.hasOrphanArchive(for: session.id) {
            await controller.select(context, instruction: "")
        }
        guard isCurrent() else { return }
        controller.setContext(context)
    }

    static func managedContextBindingMatches(
        _ context: OrchestrationSessionContext, expected: WorkspaceSession,
        current: WorkspaceSession, threadID: String,
    ) -> Bool {
        current.projectID == expected.projectID
            && RuntimeSwitchSourceBinding(current) == RuntimeSwitchSourceBinding(expected)
            && context.identity.sessionID == current.id && context.identity.accountID == current.accountID
            && context.identity.projectID == current.projectID && context.identity.threadID == threadID
            && current.threadID == threadID && context.workingDirectory == URL(fileURLWithPath: current.path)
    }

    func requireManagedSessionBinding(_ expected: WorkspaceSession, controller: OrchestrationController) throws {
        try CockpitResourceComposition.shared.requireMaterialization(expected.id)
        guard orchestration === controller, workspaceSessions.contains(where: {
            $0.projectID == expected.projectID && RuntimeSwitchSourceBinding($0) == RuntimeSwitchSourceBinding(expected)
        }) else {
            throw NativeControlError(
                "NATIVE_CONTEXT_BINDING_CHANGED: Die Session-/Account-/Thread-/CWD-Bindung wurde geändert; "
                    + "Wiederherstellung angehalten.",
            )
        }
    }

    func orchestrationContext(
        for session: WorkspaceSession,
        threadID: String,
        runtimeIdentifier: String,
        permissions: SessionPermissionConfiguration,
        connector: any OrchestrationSessionConnecting,
        commands: SessionCommandCoordinator,
        authorize: (@MainActor @Sendable () throws -> Void)? = nil,
        existingRetainedOnly: Bool = false,
    ) async throws -> OrchestrationSessionContext {
        let memoryConfiguration = try await commands.nativeRemoteSessionConfiguration(
            accountID: session.accountID, threadID: threadID, memory: session.memory,
        )
        try authorize?()
        var context = OrchestrationSessionContext(
            identity: .init(
                accountID: session.accountID, projectID: session.projectID, sessionID: session.id,
                threadID: threadID, runtimeIdentifier: runtimeIdentifier,
            ),
            title: session.session, workingDirectory: URL(fileURLWithPath: session.path),
            model: session.persistedReference?.model.map { .init(
                model: $0,
                reasoningEffort: session.persistedReference?.reasoning,
            ) },
            prefersConfiguredModelOnResume: Self.hasMatchingFixedModel(
                session,
                tasks: orchestration?.state.tasks ?? [],
            ),
            permissions: codexLeadPermissions(session.id, requested: permissions),
            backendConfiguration: memoryConfiguration,
        )
        context.autoCompactTokenLimit = codexCompactionLimit(session.id)
        let attached = if existingRetainedOnly || authorize != nil {
            try await connector.attach(context: context, existingRetainedOnly: existingRetainedOnly, authorize: {
                if let authorize {
                    try await authorize()
                }
            })
        } else {
            try await connector.attach(context: context)
        }
        try authorize?()
        try await noteManagedCoordination(
            attached,
            session: session,
            connector: connector,
            configuration: memoryConfiguration,
        )
        return attached
    }

    private func noteManagedCoordination(
        _ attached: OrchestrationSessionContext, session: WorkspaceSession,
        connector: any OrchestrationSessionConnecting, configuration: Data,
    ) async throws {
        if isProjectLeadTile(session.id) {
            let connection = try await connector.existingTerminalConnection(
                accountID: session.accountID, sessionID: session.id,
                historyAccountID: session.effectiveHistoryAccountID,
            )
            guard let connection, connection.runtimeIdentifier == attached.identity.runtimeIdentifier
            else { throw OrchestrationError.permissionChanged }
            guard let nativeConfiguration = attached.nativeCoordinationConfiguration,
                  CodexConfigurationJSON.matches(nativeConfiguration, configuration)
            else { throw NativeControlError("Die native Originalkonfiguration des Projekt-Leads ist unbestätigt.") }
            CockpitPersistentTerminals.noteConnection(
                connection, for: session, confirmedPermissions: attached.permissions,
            )
        }
    }
}
