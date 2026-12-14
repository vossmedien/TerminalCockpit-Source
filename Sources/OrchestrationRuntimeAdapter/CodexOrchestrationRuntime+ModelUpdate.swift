import CodexAppServerClient
import CoreDomain
import Foundation
import OrchestrationFeature

public extension CodexOrchestrationRuntime {
    /// Requests settings on the existing writer without Cockpit interrupt or restart calls.
    /// The retained policy parameter never authorizes replacing this live connection.
    func updateModel(
        for context: OrchestrationSessionContext,
        to selection: OrchestrationModelSelection,
        interruptActiveTurn _: Bool,
    ) async throws -> OrchestrationSessionContext {
        try await updateModel(for: context, to: selection, interruptActiveTurn: false, authorize: nil)
    }

    func updateModel(
        for context: OrchestrationSessionContext, to selection: OrchestrationModelSelection,
        interruptActiveTurn _: Bool, authorize: (@Sendable () async throws -> Void)?,
    ) async throws -> OrchestrationSessionContext {
        let generation = lifecycleGeneration
        guard !isShutDown, !context.usesTerminalInput,
              let threadID = context.identity.threadID, attachedContexts[context.identity] == context,
              let connection = connections[context.identity.accountID]
        else { throw OrchestrationError.notManaged }
        let check: @Sendable () async throws -> Void = { [weak self] in
            guard let self else { throw CancellationError() }
            try await requireModelBinding(
                context, client: connection.client, profile: connection.profile,
                generation: generation, authorize: authorize,
            )
        }
        try await check()
        let updated = try await connection.client.updateThreadSettings(
            id: threadID, model: context.model?.model == selection.model ? nil : selection.model,
            effort: selection.reasoningEffort, authorize: check,
        )
        // The write already passed its grant. Record an acknowledged effect on this same writer
        // even if the schedule expires while Codex sends its confirmation.
        try await requireModelBinding(
            context, client: connection.client, profile: connection.profile, generation: generation, authorize: nil,
        )
        guard updated.threadId == threadID, updated.threadSettings.model == selection.model,
              updated.threadSettings.effort == selection.reasoningEffort else { throw OrchestrationError.stale }
        let replacement = Self.context(context, updatingModelTo: selection)
        attachedContexts[context.identity] = replacement
        return replacement
    }
}

public extension CodexOrchestrationRuntime {
    /// Fast mode is Codex's "priority" service tier; off clears it back to the standard tier. Set
    /// through the attached app-server for the next turns, like the model.
    func updateFastMode(for context: OrchestrationSessionContext, enabled: Bool) async throws {
        guard let threadID = context.identity.threadID, attachedContexts[context.identity] == context
        else { throw OrchestrationError.notManaged }
        let connection = try await connection(for: context.identity.accountID)
        guard connection.endpoint.runtimeIdentifier == context.identity.runtimeIdentifier else {
            throw OrchestrationError.permissionChanged
        }
        let updated = try await connection.client.updateThreadSettings(
            id: threadID, model: nil, effort: nil, serviceTier: enabled ? .set(Self.fastServiceTier) : .clear,
        )
        guard updated.threadId == threadID, (updated.threadSettings.serviceTier == Self.fastServiceTier) == enabled
        else { throw OrchestrationError.stale }
    }

    static let fastServiceTier = "priority"
}

extension CodexOrchestrationRuntime {
    static func context(
        _ current: OrchestrationSessionContext,
        updatingModelTo selection: OrchestrationModelSelection,
    ) -> OrchestrationSessionContext {
        OrchestrationSessionContext(
            identity: current.identity,
            title: current.title,
            workingDirectory: current.workingDirectory,
            model: selection,
            permissions: current.permissions,
            backendConfiguration: current.backendConfiguration,
            nativeCoordinationConfiguration: current.nativeCoordinationConfiguration,
            instructionSources: current.instructionSources,
        )
    }
}

private extension CodexOrchestrationRuntime {
    func requireModelBinding(
        _ context: OrchestrationSessionContext, client: CodexAppServerClient,
        profile: CodexOrchestrationProfile, generation: UInt64,
        authorize: (@Sendable () async throws -> Void)?,
    ) async throws {
        try Task.checkCancellation()
        guard modelBindingMatches(context, client: client, profile: profile, generation: generation)
        else { throw OrchestrationError.permissionChanged }
        let current = try await validatedProfile(context.identity.accountID)
        try await authorize?()
        try Task.checkCancellation()
        guard current == profile, modelBindingMatches(context, client: client, profile: profile, generation: generation)
        else { throw OrchestrationError.permissionChanged }
    }

    func modelBindingMatches(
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
    func updateModel(
        for context: OrchestrationSessionContext, to selection: OrchestrationModelSelection,
        interruptActiveTurn: Bool, authorize: (@Sendable () async throws -> Void)?,
    ) async throws -> OrchestrationSessionContext {
        guard ownsPermissionWriter(context.identity) else { throw OrchestrationError.notManaged }
        let runtime = try existingRuntime(for: context.identity)
        let check: @Sendable () async throws -> Void = { [weak self] in
            guard let self else { throw CancellationError() }
            try await requireIsolatedModelBinding(context.identity, runtime: runtime)
            try await authorize?()
            try await requireIsolatedModelBinding(context.identity, runtime: runtime)
        }
        let updated = try await runtime.updateModel(
            for: context, to: selection, interruptActiveTurn: interruptActiveTurn, authorize: check,
        )
        try requireIsolatedModelBinding(context.identity, runtime: runtime)
        return updated
    }

    private func requireIsolatedModelBinding(
        _ identity: OrchestrationSessionIdentity, runtime: CodexOrchestrationRuntime,
    ) throws {
        try Task.checkCancellation()
        guard ownsPermissionWriter(identity), sessions[key(for: identity)] === runtime
        else { throw OrchestrationError.permissionChanged }
    }
}
