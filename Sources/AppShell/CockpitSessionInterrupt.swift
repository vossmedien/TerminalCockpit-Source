import CoreDomain
import Foundation
import OrchestrationFeature

/// TC#268 P4: how a pause or interrupt cut off a session's running turn. Every trigger (GUI,
/// iPhone, Orchestrator `pauseSession`, Scheduler, Reserve, session reopen) reports this receipt.
enum SessionInterruptReceipt: Equatable, Sendable {
    /// `turn/interrupt` on the Codex backend the Cockpit holds; false when no turn was running.
    case nativeTurn(interrupted: Bool)
    /// Marked fallback: Ctrl-C into the tile's terminal, with the reason no keyless way exists.
    case typedFallback(reason: String)
    /// Neither a held backend nor a running terminal: nothing was interrupted.
    case nothingRunning

    var detail: String {
        switch self {
        case .nativeTurn(interrupted: true): "Unterbrechung über das Protokoll zugestellt (turn/interrupt)."
        case .nativeTurn(interrupted: false): "Kein laufender Turn (über das Protokoll geprüft, turn/interrupt)."
        case let .typedFallback(reason): "Per Ctrl-C (Fallback) unterbrochen: \(reason)"
        case .nothingRunning: "Kein laufender Prozess; nichts unterbrochen."
        }
    }
}

/// Why a pause still presses Ctrl-C. Each reason names the missing keyless way.
enum SessionInterruptFallbackReason {
    /// `docs/board/probe-268-p4-2026-12-05.md`: SIGINT to the PID ends Claude Code instead of its
    /// turn, and the session channel (ADR 0027) has no interrupt.
    static let claude = "Claude Code hat keine Unterbrechung ohne Taste; SIGINT an die PID beendet den Prozess "
        + "(Messung probe-268-p4)."
    static let noHeldBackend = "Das Cockpit hält kein Backend dieser Kachel; turn/interrupt erreicht ihren Turn nicht."
    static let openCode = "OpenCode ist nicht Teil von TC#268 P4; die Taste bleibt bis zu seinem Paket."

    static func nativeFailed(_ error: Error) -> String {
        "turn/interrupt am gehaltenen Backend schlug fehl (\(error.localizedDescription))."
    }
}

extension CockpitRootView {
    /// The one way every pause trigger cuts off a running turn (TC#268 P4). Codex and DeepSeek with
    /// a backend the Cockpit holds: `turn/interrupt` on exactly that backend, no key. Claude, OpenCode
    /// and a tile without a held backend: the marked Ctrl-C fallback, its reason in the receipt.
    /// `authorize` runs before each effect; its error ends the interrupt without any fallback.
    /// A user's own interrupt (`fallsBackOnNativeError`) keeps Ctrl-C when the held backend fails;
    /// automatic triggers stay closed then.
    func interruptRunningTurn(
        _ session: WorkspaceSession, fallsBackOnNativeError: Bool = false,
        authorize: @escaping @Sendable () async throws -> Void = {},
    ) async throws -> SessionInterruptReceipt {
        // The tile as it is now: a fallback after the native wait never reaches a reopened or
        // switched replacement under the same SessionID.
        let runtime = runtimeStore.runtime(for: session.id)
        let frontend = InterruptFrontend(
            binding: RuntimeSwitchSourceBinding(workspaceSessions.first { $0.id == session.id } ?? session),
            processIdentifier: runtime?.lifecycle.processIdentifier,
        )
        var reason = session.isClaudeSession ? SessionInterruptFallbackReason.claude
            : session.isOpenCodeSession ? SessionInterruptFallbackReason.openCode
            : SessionInterruptFallbackReason.noHeldBackend
        if !session.isClaudeSession, !session.isOpenCodeSession, let orchestration {
            do {
                let interrupted = try await orchestration.interruptActiveTurn(
                    sessionID: session.id, authorize: authorize,
                )
                return recordedInterrupt(.nativeTurn(interrupted: interrupted), session: session)
            } catch OrchestrationError.notManaged {
                // No original backend for this tile: its terminal owns the turn.
            } catch {
                guard fallsBackOnNativeError else { throw error }
                reason = SessionInterruptFallbackReason.nativeFailed(error)
            }
        }
        try await authorize()
        guard runtimeStore.runtime(for: session.id) === runtime,
              workspaceSessions.contains(where: { RuntimeSwitchSourceBinding($0) == frontend.binding }),
              runtime?.lifecycle.processIdentifier == frontend.processIdentifier
        else { throw SessionInputNotWanted() }
        return try typedInterruptFallback(session, runtime: runtime, reason: reason)
    }

    /// Marked fallback (TC#268 P4): the only Ctrl-C a pause trigger presses, logged with its reason.
    private func typedInterruptFallback(
        _ session: WorkspaceSession, runtime: WorkspaceSessionRuntime?, reason: String,
    ) throws -> SessionInterruptReceipt {
        guard let lifecycle = runtime?.lifecycle, lifecycle.isRunning else {
            return recordedInterrupt(.nothingRunning, session: session)
        }
        try lifecycle.interrupt()
        return recordedInterrupt(.typedFallback(reason: reason), session: session)
    }

    private func recordedInterrupt(_ receipt: SessionInterruptReceipt, session: WorkspaceSession)
        -> SessionInterruptReceipt {
        CockpitOrchestrationLog.logger.notice(
            "interrupt \(session.id.rawValue.uuidString, privacy: .public): \(receipt.detail, privacy: .public)",
        )
        return receipt
    }
}

/// The frontend a pause was meant for: its account/thread binding and its process.
private struct InterruptFrontend {
    let binding: RuntimeSwitchSourceBinding
    let processIdentifier: Int32?
}
