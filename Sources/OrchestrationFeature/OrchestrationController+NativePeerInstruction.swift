import CoreDomain
import Foundation

public extension OrchestrationController {
    /// Delivers an already journaled user message through the retained native backend. A retained
    /// terminal writer does not make the backend unavailable: the API owns the same thread and
    /// either steers its active turn or starts its idle turn with the durable action identity.
    func deliverNativeUserInstruction(
        _ text: String, actionID: UUID, context: OrchestrationSessionContext,
        prepareTransport: @escaping @MainActor @Sendable (OrchestrationDeliveryTarget) async throws -> Void,
        authorize: @escaping @MainActor @Sendable () async throws -> Void,
    ) async throws -> OrchestrationDeliveryReceipt {
        try await deliverNativeInstruction(
            text, actionID: actionID, context: context, actionKind: .userReply,
            prepareTransport: prepareTransport, authorize: authorize,
        )
    }

    /// Transports an already journaled coordination note through the retained native backend.
    /// The caller owns durable intent/acceptance; this creates no coordinator decision or Goal.
    func deliverNativePeerInstruction(
        _ text: String, actionID: UUID, context: OrchestrationSessionContext,
        handbackPurpose: OrchestrationHandbackPurpose? = nil,
        prepareTransport: @escaping @MainActor @Sendable (OrchestrationDeliveryTarget) async throws -> Void,
        authorize: @escaping @MainActor @Sendable () async throws -> Void,
    ) async throws -> OrchestrationDeliveryReceipt {
        guard !context.usesTerminalInput else {
            NativePeerDiagnostic.record(.terminalInputGuard, error: OrchestrationError.notManaged, actionID: actionID)
            throw OrchestrationError.notManaged
        }
        return try await deliverNativeInstruction(
            text, actionID: actionID, context: context, actionKind: .peerInformation,
            handbackPurpose: handbackPurpose,
            prepareTransport: prepareTransport, authorize: authorize,
        )
    }

    private func deliverNativeInstruction(
        _ text: String, actionID: UUID, context: OrchestrationSessionContext,
        actionKind: OrchestrationActionKind,
        handbackPurpose: OrchestrationHandbackPurpose? = nil,
        prepareTransport: @escaping @MainActor @Sendable (OrchestrationDeliveryTarget) async throws -> Void,
        authorize: @escaping @MainActor @Sendable () async throws -> Void,
    ) async throws -> OrchestrationDeliveryReceipt {
        let identity = context.identity
        let task = state.tasks.first(where: { !$0.isArchived && $0.responsibleSession == identity })
        guard context.model?.provider != .claudeCode,
              task != nil || actionKind == .peerInformation,
              !delivering.contains(identity) else {
            NativePeerDiagnostic.record(.admissionGuard, error: OrchestrationError.notManaged, actionID: actionID)
            throw OrchestrationError.notManaged
        }
        delivering.insert(identity)
        defer { delivering.remove(identity) }
        let validate = nativeInstructionValidation(task: task, context: context, actionID: actionID)
        try validate()
        let snapshot = try await validatedPeerSnapshot(context, actionID: actionID, validate: validate)
        // A lead's already-authorized peer receipt does not require a global coordinator task.
        // Its action ID supplies correlation only; no task, Goal or execution authority is created.
        var decision = OrchestrationDecision(
            actionID: actionID, taskID: task?.id ?? .init(rawValue: actionID), target: identity,
            sourceRevision: task?.snapshot.revision ?? 0,
            policyRevision: state.settings.policy.version, mode: state.settings.mode,
            proposal: text, deliveredInstruction: text, reason: "Already authorized peer information",
            createdAt: Date(), updatedAt: Date(),
        )
        decision.actionKind = actionKind
        decision.handbackPurpose = handbackPurpose
        return try await NativePeerDiagnostic.capture(.deliveryAwait, actionID: actionID) {
            try await runtime.deliver(
                decision, expected: snapshot, model: nil, prepareTransport: prepareTransport,
            ) {
                try await NativePeerDiagnostic.capture(.authorizationAwait, actionID: actionID, operation: authorize)
                try await validate()
            }
        }
    }

    /// The runtime snapshot of the peer, read between two validations and bound to the same identity.
    private func validatedPeerSnapshot(
        _ context: OrchestrationSessionContext, actionID: UUID,
        validate: @MainActor @Sendable () throws -> Void,
    ) async throws -> OrchestrationRuntimeSnapshot {
        let snapshot = try await NativePeerDiagnostic.capture(.snapshotAwait, actionID: actionID) {
            try await runtime.snapshot(for: context)
        }
        try validate()
        guard snapshot.identity == context.identity else {
            NativePeerDiagnostic.record(
                .snapshotIdentityGuard,
                error: OrchestrationError.notManaged,
                actionID: actionID,
            )
            throw OrchestrationError.notManaged
        }
        return snapshot
    }

    private func nativeInstructionValidation(
        task: OrchestrationTask?, context: OrchestrationSessionContext, actionID: UUID,
    ) -> @MainActor @Sendable () throws -> Void {
        let identity = context.identity
        return { [weak self] in
            // Peer information may run without a task; a bound task must still be the same open one.
            guard let self, workAllowed(), currentContext(forSession: identity.sessionID) == context,
                  task.map({ bound in
                      state.tasks.contains(where: {
                          $0.id == bound.id && !$0.isArchived && $0.responsibleSession == identity
                      })
                  }) ?? true
            else {
                NativePeerDiagnostic.record(
                    .bindingGuard,
                    error: OrchestrationError.permissionChanged,
                    actionID: actionID,
                )
                throw OrchestrationError.permissionChanged
            }
        }
    }
}
