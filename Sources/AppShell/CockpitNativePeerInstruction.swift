import CoreDomain
import Foundation
import OrchestrationFeature
import TerminalAPI

extension CockpitRootView {
    func recordNativePeerWait(_ intentID: String, session: SessionID, error: Error) async {
        let journal = NativeInstructionJournal.shared
        guard let current = try? await journal.lookup(intentID), current.receipt.phase == .waiting,
              ["external-note", "session-note", "lead-handback"].contains(current.receipt.authorizationScope)
              || current.receipt.target.engineIdentifier == "codex"
              && windowRegistry.hotSession(for: session)?.providerDescriptor.supportsCodexGoalProtocol == true
        else { return }
        CockpitNativeDeliveryDiagnostic.record(.peerWait, error: error, receiptID: current.receipt.receiptID)
        let detail = CockpitNativeDeliveryDiagnostic.waitDetail(existing: current.receipt.detail, error: error)
        NativeInputHolds.note(session, detail)
        if current.receipt.detail != detail {
            _ = try? await journal.transition(
                intentID, to: .waiting, detail: detail, expectedReceipt: current.receipt,
            )
        }
    }

    /// A direct project-lead message is a user's own turn. It uses the retained backend even
    /// while its CLI is busy, so it does not wait for or compete with terminal typing. Every user text
    /// to a Claude tile takes the tile's socket the same way; false leaves it to the typed lane.
    func deliverNativeUserInstructionIfSupported(
        _ record: NativeInstructionRecord, session: WorkspaceSession,
    ) async throws -> Bool {
        if session.isClaudeSession {
            return try await deliverNativeUserInstructionOverOwnChannel(record, session: session) != .typed
        }
        // OpenCode has no native turn backend: it must fall through to the typed lane instead of
        // deferring forever on a Codex-only context lookup.
        guard let scope = record.receipt.authorizationScope, Self.isDirectNativeUserInstructionScope(scope),
              record.senderIdentifier == SessionInputSender.user.rawValue,
              record.receipt.launchPlan == nil, record.receipt.projectLead != nil,
              session.providerDescriptor.supportsCodexGoalProtocol
        else { return false }
        guard let controller = orchestration,
              let context = controller.currentContext(forSession: session.id)
        else { throw SessionInputNotReady() }
        let journal = NativeInstructionJournal.shared
        let validate = try nativeUserInstructionAuthorization(record, session: session, context: context)
        try await validate()
        let receipt = try await controller.deliverNativeUserInstruction(
            record.text, actionID: record.receipt.receiptID, context: context,
            prepareTransport: { target in
                try await validate()
                guard journal.records[record.receipt.intentID]?.receipt.phase == .waiting else {
                    throw SessionInputNotWanted()
                }
                let targetTurnID: String? = switch target {
                case let .activeTurn(turnID): turnID
                case .newTurn: nil
                }
                try await journal.transition(
                    record.receipt.intentID, to: .sending, observedThreadID: session.threadID,
                    nativeTargetTurnID: targetTurnID,
                )
                try await validate()
            },
            authorize: { try await validate() },
        )
        guard receipt.hasTurnID, !receipt.turnID.isEmpty else { throw SessionInputNotReady() }
        try await journal.transition(
            record.receipt.intentID, to: .accepted,
            detail: "Native backend accepted the user message directly.",
            observedThreadID: session.threadID, nativeTurnID: receipt.turnID,
        )
        return true
    }

    /// Only managed Codex peer notes use this lane. Unsupported CLIs retain their existing
    /// writer; once native delivery begins, an uncertain result never falls back to typing.
    func deliverNativePeerInstructionIfSupported(
        _ record: NativeInstructionRecord, session: WorkspaceSession,
    ) async throws -> Bool {
        guard let scope = record.receipt.authorizationScope,
              ["external-note", "session-note", "lead-handback"].contains(scope),
              record.senderIdentifier == SessionInputSender.peer.rawValue,
              session.providerDescriptor.supportsCodexGoalProtocol
        else { return false }
        guard let context = try await nativePeerContext(record, session: session),
              let controller = orchestration else {
            await noteCodexNativeTypedFallback(
                record, session: session, reason: Self.noCodexBackendReason,
            )
            return false
        }
        let validate = try nativePeerInstructionAuthorization(record, session: session, context: context)
        try await validate()
        let prepare = nativeJournalPrepareTransport(record, session: session, validate: validate)
        let receipt = try await controller.deliverNativePeerInstruction(
            record.text, actionID: record.receipt.receiptID, context: context,
            handbackPurpose: leadHandbackPurpose(for: record, target: context.identity),
            prepareTransport: prepare, authorize: { try await validate() },
        )
        guard receipt.hasTurnID, !receipt.turnID.isEmpty else { throw SessionInputNotReady() }
        try await NativeInstructionJournal.shared.transition(
            record.receipt.intentID, to: .accepted, detail: "Native backend accepted the peer note directly.",
            observedThreadID: session.threadID, nativeTurnID: receipt.turnID,
        )
        return true
    }

    func nativeJournalPrepareTransport(
        _ record: NativeInstructionRecord, session: WorkspaceSession,
        validate: @escaping @MainActor @Sendable () async throws -> Void,
    ) -> @MainActor @Sendable (OrchestrationDeliveryTarget) async throws -> Void {
        { target in
            try await validate()
            let journal = NativeInstructionJournal.shared
            guard journal.records[record.receipt.intentID]?.receipt.phase == .waiting else {
                throw SessionInputNotWanted()
            }
            let targetTurnID: String? = switch target {
            case let .activeTurn(turnID): turnID
            case .newTurn: nil
            }
            try await journal.transition(
                record.receipt.intentID, to: .sending, observedThreadID: session.threadID,
                nativeTargetTurnID: targetTurnID,
            )
            try await validate()
        }
    }

    private func nativePeerContext(
        _ record: NativeInstructionRecord, session: WorkspaceSession,
    ) async throws -> OrchestrationSessionContext? {
        if record.receipt.authorizationScope == "lead-handback" {
            return try await nativeLeadHandbackContext(record, session: session)
        }
        return try await nativePeerContext(session, managedLead: isProjectLeadTile(session.id))
    }

    private func nativePeerContext(
        _ session: WorkspaceSession, managedLead: Bool,
    ) async throws -> OrchestrationSessionContext? {
        if managedLead {
            if orchestration?.currentContext(forSession: session.id).map(\.usesTerminalInput) ?? true {
                _ = await reattachRetainedCodexBackend(session)
                try await superviseRetainedCodexSession(session)
            }
            guard let context = orchestration?.currentContext(forSession: session.id), !context.usesTerminalInput
            else {
                // Lead notes may bypass a held terminal queue, but never fall back to typing.
                throw SessionInputNotReady()
            }
            return context
        }
        return await ensureCodexAppServerContext(for: session)
    }

    func codexInstructionAuthorization(
        _ record: NativeInstructionRecord, session: WorkspaceSession, context: OrchestrationSessionContext,
    ) throws -> @MainActor @Sendable () async throws -> Void {
        guard let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.isRunning,
              let process = runtime.lifecycle.existingProcessIdentity else { throw SessionInputNotReady() }
        let journal = NativeInstructionJournal.shared
        let binding = RuntimeSwitchSourceBinding(session)
        let historyAccountID = session.effectiveHistoryAccountID
        return {
            let (current, receipt) = try validatedCodexBinding(
                record, session: session, binding: binding, context: context, runtime: runtime, process: process,
            )
            guard current.effectiveHistoryAccountID == historyAccountID else { throw SessionInputNotWanted() }
            if receipt.authorizationID != nil {
                guard let scope = receipt.authorizationScope,
                      let check = journal.authorizations[scope] else { throw SessionInputNotReady() }
                try await requireNativePeerReadiness(check(receipt), receipt: receipt)
            }
            try await verifyCodexTargetUnchanged(
                receipt, current: current, binding: binding, context: context, runtime: runtime, process: process,
            )
            try await requireBoundCompanionInstructionExecution(receipt)
            try CockpitAutonomousWorkerAuthority.require(receipt)
            try requireProjectLeadInstructionExecution(receipt)
            try requireScheduledOrchestratorInstructionExecution(receipt)
            try requireWorkerReportExecution(receipt)
            if receipt.authorizationScope == "external-note" {
                try requireExternalNoteAllowed(current)
            }
            // STOP may land while the checks above await; it must hold right before the transport.
            guard !CockpitGlobalStopPolicy.shared.isStopped, !scopeStopped(current) else {
                throw SessionInputNotWanted()
            }
        }
    }

    private func nativePeerInstructionAuthorization(
        _ record: NativeInstructionRecord, session: WorkspaceSession, context: OrchestrationSessionContext,
    ) throws -> @MainActor @Sendable () async throws -> Void {
        guard let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.isRunning,
              let process = runtime.lifecycle.existingProcessIdentity else { throw SessionInputNotReady() }
        let journal = NativeInstructionJournal.shared
        let binding = RuntimeSwitchSourceBinding(session)
        return {
            let (current, receipt) = try validatedCodexBinding(
                record, session: session, binding: binding, context: context, runtime: runtime, process: process,
            )
            guard let scope = receipt.authorizationScope, let check = journal.authorizations[scope]
            else { throw SessionInputNotWanted() }
            try await requireNativePeerReadiness(check(receipt), receipt: receipt)
            try await verifyCodexTargetUnchanged(
                receipt, current: current, binding: binding, context: context, runtime: runtime, process: process,
            )
            try requireExternalNoteAllowed(current, allowManagedChat: ["session-note", "lead-handback"].contains(scope))
        }
    }

    private func validatedCodexBinding(
        _ record: NativeInstructionRecord, session: WorkspaceSession, binding: RuntimeSwitchSourceBinding,
        context: OrchestrationSessionContext, runtime: WorkspaceSessionRuntime, process: TerminalProcessIdentity,
    ) throws -> (WorkspaceSession, NativeInstructionReceipt) {
        let journal = NativeInstructionJournal.shared
        guard let current = windowRegistry.hotSession(for: session.id),
              RuntimeSwitchSourceBinding(current) == binding, current.permissions == session.permissions,
              orchestration?.currentContext(forSession: session.id) == context,
              context.identity.accountID == current.accountID, context.identity.threadID == current.threadID,
              context.workingDirectory == URL(fileURLWithPath: current.path),
              runtimeStore.runtime(for: current.id) === runtime, runtime.lifecycle.isRunning,
              runtime.lifecycle.existingProcessIdentity == process,
              let receipt = journal.records[record.receipt.intentID]?.receipt,
              receipt.payloadDigest == record.receipt.payloadDigest,
              [.waiting, .sending].contains(receipt.phase) else { throw SessionInputNotWanted() }
        return (current, receipt)
    }

    private func verifyCodexTargetUnchanged(
        _ receipt: NativeInstructionReceipt, current: WorkspaceSession, binding: RuntimeSwitchSourceBinding,
        context: OrchestrationSessionContext, runtime: WorkspaceSessionRuntime, process: TerminalProcessIdentity,
    ) async throws {
        let target = await nativeInstructionTarget(current)
        let currentMatches = windowRegistry.hotSession(for: binding.sessionID)
            .map { RuntimeSwitchSourceBinding($0) == binding } == true
        guard Self.matchesNativeTarget(receipt, actual: target),
              currentMatches,
              runtimeStore.runtime(for: current.id) === runtime,
              runtime.lifecycle.existingProcessIdentity == process,
              orchestration?.currentContext(forSession: current.id) == context,
              NativeInstructionJournal.shared.records[receipt.intentID]?.receipt == receipt
        else { throw SessionInputNotWanted() }
    }

    private func requireNativePeerReadiness(
        _ readiness: NativeInstructionReadiness, receipt: NativeInstructionReceipt,
    ) async throws {
        let journal = NativeInstructionJournal.shared
        switch readiness {
        case .ready: return
        case let .wait(reason):
            if receipt.phase == .waiting, receipt.detail != reason {
                try await journal.transition(receipt.intentID, to: .waiting, detail: reason)
            }
            throw SessionInputNotReady()
        case let .reject(reason):
            if receipt.phase == .waiting {
                try await journal.transition(receipt.intentID, to: .rejected, detail: reason)
            }
            throw SessionInputNotWanted()
        }
    }

    private func nativeUserInstructionAuthorization(
        _ record: NativeInstructionRecord, session: WorkspaceSession, context: OrchestrationSessionContext,
    ) throws -> @MainActor @Sendable () async throws -> Void {
        guard let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.isRunning,
              let process = runtime.lifecycle.existingProcessIdentity else { throw SessionInputNotReady() }
        let binding = RuntimeSwitchSourceBinding(session)
        return {
            let (current, receipt) = try validatedCodexBinding(
                record, session: session, binding: binding, context: context, runtime: runtime, process: process,
            )
            try await requireNativeUserInstructionAuthority(receipt)
            try requireProjectLeadInstructionExecution(receipt)
            try await verifyCodexTargetUnchanged(
                receipt, current: current, binding: binding, context: context, runtime: runtime, process: process,
            )
            try requireCompanionNativeUserInstructionFence(receipt)
        }
    }
}
