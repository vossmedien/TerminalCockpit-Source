import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature

extension CockpitRootView {
    func applySessionModelSwitch(
        _ current: WorkspaceSession, reference _: ProjectSessionReference,
        selection: SessionModelSelection, policy: SessionHandoffTurnPolicy,
        recordsManualModelChoice: Bool = true, authorization: CockpitModelSwitchAuthorization? = nil,
        authorize: (@MainActor @Sendable () throws -> Void)? = nil,
    ) async throws {
        try await authorization?.authorize()
        let request = runtimeSwitchRequest(for: current)
        var target = request.runtimeTarget
        target.model = selection.model
        target.reasoningEffort = selection.reasoningEffort
        try await performRuntimeSwitch(
            current, request: request, from: request.runtimeTarget, to: target, options: .init(policy: policy),
            recordsManualModelChoice: recordsManualModelChoice, modelAuthorization: authorization,
            authorize: { try authorize?(); try authorization?.requireCurrent() },
        )
    }

    func performNativeModelChange(
        _ current: WorkspaceSession, reference: ProjectSessionReference,
        selection: SessionModelSelection, policy: SessionHandoffTurnPolicy,
        recordsManualModelChoice: Bool = true, authorization: CockpitModelSwitchAuthorization? = nil,
        authorize: (@MainActor @Sendable () throws -> Void)? = nil,
    ) async throws {
        try requireCodexLeadPermissions(current)
        let effect: @MainActor @Sendable () async throws -> Void = {
            try authorize?()
            try await authorization?.authorize()
            try authorize?()
        }
        try await effect()
        if let context = orchestration?.currentContext(forSession: current.id), !context.usesTerminalInput {
            try await switchManagedModel(
                current, context: context, selection: selection, policy: policy, authorization: authorization,
                recordsManualModelChoice: recordsManualModelChoice,
                authorize: authorization != nil || authorize != nil ? effect : nil,
            )
            return
        }
        try await switchTerminalModel(
            current, reference: reference, selection: selection, policy: policy, authorization: authorization,
            authorize: effect, retainsInstructions: authorization != nil || authorize != nil,
        )
    }

    private func switchTerminalModel(
        _ current: WorkspaceSession, reference: ProjectSessionReference,
        selection: SessionModelSelection, policy: SessionHandoffTurnPolicy,
        authorization: CockpitModelSwitchAuthorization?,
        authorize: @escaping @MainActor @Sendable () async throws -> Void, retainsInstructions: Bool,
    ) async throws {
        guard let sessionCommands, let threadID = current.threadID else {
            throw SessionCommandError.accountUnavailable
        }
        let binding = RuntimeSwitchSourceBinding(current)
        try requireCurrentModelSource(binding)
        await sessionCommands.bindThreadHistory(
            accountID: current.accountID, threadID: threadID,
            historyAccountID: current.effectiveHistoryAccountID,
        )
        try requireCurrentModelSource(binding)
        try await authorize()
        let rollback = try await sessionCommands.open(
            reference, retainedInstructions: retainsInstructions ? current.instructions : nil,
        )
        try requireCurrentModelSource(binding)
        try await authorize()
        let modelAuthorization: (@Sendable () async throws -> Void)? = if retainsInstructions {
            { try await authorize() }
        } else {
            nil
        }
        let launch = try await sessionCommands.switchModel(
            reference, to: selection, turnPolicy: policy,
            authorize: modelAuthorization,
            retainedInstructions: retainsInstructions ? current.instructions : nil,
        )
        try requireCurrentModelSource(binding)
        try await authorize()
        try await replaceModelLaunch(
            launch, in: current, rollback: rollback, authorization: authorization, authorize: authorize,
        )
    }

    private func requireCurrentModelSource(_ binding: RuntimeSwitchSourceBinding) throws {
        try Task.checkCancellation()
        guard let current = windowRegistry.hotSession(for: binding.sessionID),
              RuntimeSwitchSourceBinding(current) == binding else { throw OrchestrationError.stale }
    }

    /// The native server keeps the thread and terminal. Starting a local CLI here would
    /// leave orchestration reading a different, idle writer for the same thread.
    private func switchManagedModel(
        _ current: WorkspaceSession, context: OrchestrationSessionContext,
        selection: SessionModelSelection, policy: SessionHandoffTurnPolicy,
        authorization: CockpitModelSwitchAuthorization?, recordsManualModelChoice: Bool,
        authorize: (@MainActor @Sendable () async throws -> Void)?,
    ) async throws {
        try requireCodexLeadPermissions(current.withPermissions(context.permissions))
        guard let orchestration, let orchestrationConnector else { throw OrchestrationError.unavailable }
        let updated = try await orchestrationConnector.updateModel(
            for: context, to: .init(model: selection.model, reasoningEffort: selection.reasoningEffort),
            interruptActiveTurn: policy == .interruptActiveTurn,
            authorize: authorize,
        )
        let replacement = try recordAcknowledgedModel(
            current, expected: context, updated: updated, authorization: authorization,
        )
        guard await persistSessionsAndTiles() else {
            try await rollbackManagedModel(
                current, replacement: replacement, updated: updated, authorization: authorization,
                authorize: authorize,
            )
            throw SessionCommandUIError.persistenceUnavailable
        }
        guard orchestration.currentContext(forSession: current.id) == updated else {
            throw OrchestrationError.stale
        }
        await orchestration.recordModelSelection(updated, recordsManualChoice: recordsManualModelChoice)
    }

    /// A native acknowledgement records an effect already authorized by the writer. Expiry
    /// prevents further effects, but must not leave the controller bound to the old settings.
    private func recordAcknowledgedModel(
        _ source: WorkspaceSession, expected: OrchestrationSessionContext,
        updated: OrchestrationSessionContext, authorization: CockpitModelSwitchAuthorization?,
    ) throws -> WorkspaceSession {
        guard let orchestration, let current = windowRegistry.hotSession(for: source.id),
              RuntimeSwitchSourceBinding(current) == RuntimeSwitchSourceBinding(source),
              orchestration.currentContext(forSession: source.id) == expected,
              updated.identity == expected.identity, let model = updated.model, let effort = model.reasoningEffort
        else { throw OrchestrationError.stale }
        let replacement = current.withConfiguredModel(model.model, reasoning: effort)
        // Advancing an expired grant is unnecessary; a rollback must still pass its original grant.
        try? authorization?.expectsWorkspace(replacement)
        replaceWorkspaceSession(replacement)
        runtimeStore.runtime(for: source.id)?.updateDescriptor(replacement)
        orchestration.setContext(updated)
        return replacement
    }

    private func rollbackManagedModel(
        _ current: WorkspaceSession, replacement: WorkspaceSession, updated: OrchestrationSessionContext,
        authorization: CockpitModelSwitchAuthorization?,
        authorize: (@MainActor @Sendable () async throws -> Void)?,
    ) async throws {
        guard let orchestrationConnector else { throw OrchestrationError.unavailable }
        try await authorize?()
        let restored = try await orchestrationConnector.updateModel(
            for: updated, to: .init(model: current.model, reasoningEffort: current.reasoning),
            interruptActiveTurn: false, authorize: authorize,
        )
        _ = try recordAcknowledgedModel(
            replacement, expected: updated, updated: restored, authorization: authorization,
        )
        _ = await persistSessionsAndTiles()
    }

    func replaceModelLaunch(
        _ launch: CodexSessionLaunch,
        in current: WorkspaceSession,
        rollback: CodexSessionLaunch,
        authorization: CockpitModelSwitchAuthorization? = nil,
        authorize supplied: (@MainActor @Sendable () async throws -> Void)? = nil,
    ) async throws {
        let authorize = supplied ?? { try await authorization?.authorize() }
        let replacement = current.replacing(with: launch)
        guard let runtime = runtimeStore.runtime(for: current.id) ?? runtimeStore.materialize(current) else {
            throw SessionCommandUIError.runtimeUnavailable
        }
        do {
            try await replaceAuthorizedModelLaunch(
                launch,
                session: replacement,
                runtime: runtime,
                authorization: authorization,
                authorize: authorize,
            )
        } catch {
            try await replaceAuthorizedModelLaunch(
                rollback,
                session: current,
                runtime: runtime,
                authorization: authorization,
                authorize: authorize,
            )
            throw error
        }
        try authorization?.expectsWorkspace(replacement)
        replaceWorkspaceSession(replacement)
        guard await persistSessionsAndTiles() else {
            try await authorize()
            try authorization?.expectsWorkspace(current)
            replaceWorkspaceSession(current)
            try await replaceAuthorizedModelLaunch(
                rollback,
                session: current,
                runtime: runtime,
                authorization: authorization,
                authorize: authorize,
            )
            _ = await persistSessionsAndTiles()
            throw SessionCommandUIError.persistenceUnavailable
        }
    }

    private func replaceAuthorizedModelLaunch(
        _ launch: CodexSessionLaunch, session: WorkspaceSession, runtime: WorkspaceSessionRuntime,
        authorization: CockpitModelSwitchAuthorization?,
        authorize: @escaping @MainActor @Sendable () async throws -> Void,
    ) async throws {
        try await authorize()
        let receipt = try authorization?.beginReplacement()
        try await runtime.replaceDescriptor(
            session, configuration: launch.plan.configuration,
            stillWanted: authorization?.stillWanted,
            replacementReceipt: receipt,
            authorizeLaunch: authorize,
        )
    }
}
