import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature
import TerminalAPI

private enum NativeUserInstructionDeliveryAttempt {
    case delivered
    case unsupported
    case deferred
}

extension CockpitRootView {
    func deliverNativeInstructionTransport(
        _ record: NativeInstructionRecord, session: WorkspaceSession,
    ) async throws {
        switch await deliverDirectNativeUserInstruction(record, session: session) {
        case .delivered, .deferred:
            return
        case .unsupported:
            break
        }
        if try await relayCompanionInstructionInTurn(record, session: session) {
            return
        }
        switch try await deliverNativeInstructionOverOwnChannel(record, session: session) {
        case .settled, .deferred:
            return
        case .typed:
            // A returned record changed its revision; the typed lane takes it on the next round.
            guard NativeInstructionJournal.shared.records[record.receipt.intentID]?.receipt == record.receipt
            else { return }
        }
        if try await deliverNativePeerInstructionIfSupported(record, session: session) {
            return
        }
        if try await deliverNativeCodexInstructionIfSupported(record, session: session) {
            return
        }
        guard let lifecycle = await nativeInputLifecycle(record, session: session) else { return }
        ClaudeUnsentMessages.pending[session.id] = nil
        ClaudeUnsentMessages.processes[session.id] = nil
        try await typeNativeInstruction(record, session: session, lifecycle: lifecycle)
    }

    private func deliverDirectNativeUserInstruction(
        _ record: NativeInstructionRecord, session: WorkspaceSession,
    ) async -> NativeUserInstructionDeliveryAttempt {
        do {
            return try await (deliverNativeUserInstructionIfSupported(record, session: session))
                ? .delivered : .unsupported
        } catch {
            await retainNativeUserInstructionForRetry(record, session: session, error: error)
            // Direct delivery has its own idempotency key. Do not fall through to terminal typing
            // after it reports an error: the original backend may have accepted it.
            return .deferred
        }
    }

    /// A native user message may steer an active Codex turn through its retained lease. If that
    /// lease is temporarily absent, preserve the original receipt and reattach only that exact
    /// existing backend. We never create a replacement session or repeat the user message here.
    private func retainNativeUserInstructionForRetry(
        _ record: NativeInstructionRecord, session: WorkspaceSession, error: Error,
    ) async {
        let journal = NativeInstructionJournal.shared
        guard let current = try? await journal.lookup(record.receipt.intentID) else { return }
        switch current.receipt.phase {
        case .sending:
            _ = try? await journal.transition(
                record.receipt.intentID,
                to: .unknown,
                detail: "Direkte Zustellung ist nach Versandbeginn ungeklärt; kein erneuter Versand.",
            )
        case .waiting:
            let detail = nativeUserInstructionWaitDetail(error)
            if current.receipt.detail != detail {
                _ = try? await journal.transition(record.receipt.intentID, to: .waiting, detail: detail)
            }
            await restoreNativeUserInstructionTransportIfEligible(record, session: session)
        default:
            break
        }
    }

    private func nativeUserInstructionWaitDetail(_ error: Error) -> String {
        switch error as? OrchestrationError {
        case .notManaged:
            "Die Originalverbindung für die direkte Zustellung wird erneut angebunden."
        case .unavailable:
            "Die direkte Zustellung ist momentan nicht verbunden; Wiederanbindung wird geprüft."
        case .stale:
            "Die direkte Zustellbindung wird erneuert; die Nachricht bleibt vorgemerkt."
        case .permissionChanged:
            "Die Versandfreigabe wird erneut geprüft; die Nachricht bleibt vorgemerkt."
        default:
            "Die direkte Zustellung wartet auf die Originalverbindung; die Nachricht bleibt vorgemerkt."
        }
    }

    private func restoreNativeUserInstructionTransportIfEligible(
        _ record: NativeInstructionRecord, session: WorkspaceSession,
    ) async {
        guard !session.isClaudeSession,
              record.senderIdentifier == SessionInputSender.user.rawValue,
              Self.isDirectNativeUserInstructionScope(record.receipt.authorizationScope),
              record.receipt.projectLead != nil,
              let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.isRunning,
              let process = runtime.lifecycle.existingProcessIdentity
        else { return }

        do {
            try await requireCompanionNativeUserRecovery(record, session: session, runtime: runtime, process: process)
        } catch { return }

        if CockpitPersistentTerminals.hasSessionServer(for: session) {
            do { try await superviseRetainedCodexSession(session) }
            catch { orchestration?.reportConnectionError(error) }
            return
        }
        if CockpitPersistentTerminals.needsManagedBackendReattachment(for: session, process: process) {
            guard await reattachRetainedCodexBackend(session) else { return }
            do { try await superviseRetainedCodexSession(session) }
            catch { orchestration?.reportConnectionError(error) }
            return
        }
        guard CockpitPersistentTerminals.permitsAutomaticSupervision(for: session, process: process) else { return }
        await superviseCodexCLI(session)
    }

    private func requireCompanionNativeUserRecovery(
        _ record: NativeInstructionRecord, session: WorkspaceSession,
        runtime: WorkspaceSessionRuntime, process: TerminalProcessIdentity,
    ) async throws {
        guard record.receipt.authorizationScope == CockpitCompanionQueuedInstructions.directScope else { return }
        guard let current = NativeInstructionJournal.shared.records[record.receipt.intentID],
              current.receipt.phase == .waiting, current.text == record.text,
              current.receipt.target == record.receipt.target,
              current.receipt.payloadDigest == record.receipt.payloadDigest else { throw SessionInputNotWanted() }
        try await requireCompanionNativeUserInstruction(current.receipt)
        guard runtimeStore.runtime(for: session.id) === runtime,
              runtime.lifecycle.existingProcessIdentity == process,
              workspaceSessions.first(where: { $0.id == session.id }).map({
                  Self.sameCompanionInstructionBinding(session, $0)
              }) == true else { throw SessionInputNotWanted() }
        try requireCompanionNativeUserInstructionFence(current.receipt)
    }
}
