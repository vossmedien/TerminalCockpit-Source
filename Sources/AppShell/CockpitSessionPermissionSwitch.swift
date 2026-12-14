import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature

extension CockpitRootView {
    /// UI and coordinator share the same bound change; the tile/thread identity stays intact.
    func applySessionPermissionSwitch(
        _ source: WorkspaceSession, to permissions: SessionPermissionConfiguration,
        policy: SessionHandoffTurnPolicy,
        authorize: @escaping @MainActor () throws -> Void = {},
    ) async throws {
        try requireCodexLeadPermissions(source)
        try await requireRuntimeSwitchSourceReady(source)
        let permissions = codexLeadPermissions(source.id, requested: permissions)
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        guard source.providerDescriptor.supportsCodexGoalProtocol else {
            throw NativeControlError(String(
                localized: "Berechtigungswechsel für diese Engine ist nicht verfügbar.", bundle: .main,
            ))
        }
        try CockpitNativeThreadMutation.begin(source.id)
        defer { CockpitNativeThreadMutation.end(source.id) }
        let binding = RuntimeSwitchSourceBinding(source)
        let check: @MainActor @Sendable () throws -> Void = {
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            try authorize()
            guard let current = windowRegistry.hotSession(for: source.id),
                  RuntimeSwitchSourceBinding(current) == binding else { throw CancellationError() }
        }
        try check()
        if let context = orchestration?.currentContext(forSession: source.id), !context.usesTerminalInput {
            try await updateManagedPermissions(
                source, context: context, permissions: permissions, permit: permit, authorize: authorize, check: check,
            )
            return
        }
        guard !isProjectLeadTile(source.id) else { throw Self.codexLeadConfigurationRestoreRequired }
        guard let commands = sessionCommands, let reference = modelSwitchReference(for: source),
              let threadID = source.threadID else { throw SessionCommandError.accountUnavailable }
        await commands.bindThreadHistory(
            accountID: source.accountID, threadID: threadID, historyAccountID: source.effectiveHistoryAccountID,
        )
        try check()
        let rollback = try await commands.open(reference)
        try check()
        let launch = try await commands.switchPermissions(reference, to: permissions, turnPolicy: policy)
        try check()
        try await replaceModelLaunch(launch, in: source, rollback: rollback)
    }

    private func updateManagedPermissions(
        _ source: WorkspaceSession, context: OrchestrationSessionContext,
        permissions: SessionPermissionConfiguration, permit: CockpitGlobalStopPermit,
        authorize: @escaping @MainActor () throws -> Void, check: @escaping @MainActor () throws -> Void,
    ) async throws {
        guard let controller = orchestration, let connector = orchestrationConnector else {
            throw OrchestrationError.unavailable
        }
        try await requireCodexLeadNativeConfiguration(source, context: context, check: check)
        let updated = try await connector.updatePermissions(for: context, to: permissions) { @MainActor in
            try check()
            guard orchestration === controller, controller.currentContext(forSession: source.id) == context else {
                throw OrchestrationError.stale
            }
        }
        try check()
        guard controller.currentContext(forSession: source.id) == context else {
            throw OrchestrationError.stale
        }
        let replacement = source.withPermissions(permissions)
        replaceWorkspaceSession(replacement)
        runtimeStore.runtime(for: source.id)?.updateDescriptor(replacement)
        guard await persistSessionsAndTiles() else {
            try await rollbackManagedPermissions(
                source, replacement: replacement, oldContext: context, updatedContext: updated,
                controller: controller, connector: connector, permit: permit, authorize: authorize,
            )
            throw SessionCommandUIError.persistenceUnavailable
        }
        guard windowRegistry.hotSession(for: replacement.id)
            .map({ RuntimeSwitchSourceBinding($0) == RuntimeSwitchSourceBinding(replacement) }) == true,
            controller.currentContext(forSession: source.id) == context else { throw OrchestrationError.stale }
        controller.setContext(updated)
    }

    private func rollbackManagedPermissions(
        _ source: WorkspaceSession, replacement: WorkspaceSession,
        oldContext: OrchestrationSessionContext, updatedContext: OrchestrationSessionContext,
        controller: OrchestrationController, connector: any OrchestrationSessionConnecting,
        permit: CockpitGlobalStopPermit, authorize: @escaping @MainActor () throws -> Void,
    ) async throws {
        let check: @Sendable () async throws -> Void = { @MainActor in
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            try authorize()
            guard orchestration === controller,
                  controller.currentContext(forSession: source.id) == oldContext,
                  windowRegistry.hotSession(for: replacement.id)
                  .map({ RuntimeSwitchSourceBinding($0) == RuntimeSwitchSourceBinding(replacement) }) == true
            else { throw OrchestrationError.stale }
        }
        try await check()
        let restored = try await connector.updatePermissions(
            for: updatedContext, to: codexLeadPermissions(source.id, requested: source.permissions), authorize: check,
        )
        try await check()
        controller.setContext(restored)
        replaceWorkspaceSession(source)
        runtimeStore.runtime(for: source.id)?.updateDescriptor(source)
        _ = await persistSessionsAndTiles()
    }
}

extension WorkspaceSession {
    func withPermissions(_ permissions: SessionPermissionConfiguration) -> WorkspaceSession {
        WorkspaceSession(
            id: id, threadID: threadID, projectID: projectID, accountID: accountID,
            historyAccountID: historyAccountID, project: project, session: session, account: account,
            model: model, reasoning: reasoning, permissions: permissions, memory: memory,
            computerUsePolicy: computerUsePolicy, path: path, activity: activity, instructions: instructions,
            transcript: transcript, updatedAt: updatedAt, lastActivityAt: lastActivityAt,
            restoration: restoration, handoffOrigin: handoffOrigin, provider: provider,
        )
    }
}
