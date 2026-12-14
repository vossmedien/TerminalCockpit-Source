import CodexAPI
import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature
import TerminalAPI

/// Result of offering a text to a Codex or DeepSeek tile over its app-server (`turn/start` or `turn/steer`).
/// `deferred` sent nothing and may be retried; `fallback` sent nothing and names why the caller may type
/// it as a marked fallback; `unconfirmed` began the transport with an unknown result: never retried or typed.
enum CodexAppServerDeliveryOutcome: Equatable {
    case accepted(turnID: String)
    case deferred(reason: String)
    case fallback(reason: String)
    case unconfirmed(reason: String)
}

/// Whether a delivery reached `prepareTransport`; a class because the `@Sendable` closures share it.
@MainActor
final class CodexTransportBegan {
    var value = false
}

/// Records marked Codex/DeepSeek fallbacks to terminal typing (no silent typing, TC#268 P6).
@MainActor
enum CodexTypedFallbacks {
    struct Entry: Equatable {
        let context: String
        let reason: String
    }

    static var lastBySession: [SessionID: Entry] = [:]
    /// Per native intent, so another fallback on the same tile cannot erase the receipt's reason.
    static var nativeReasons: [String: String] = [:]

    static func record(context: String, session: WorkspaceSession, reason: String) {
        lastBySession[session.id] = Entry(context: context, reason: reason)
        if context.hasPrefix("native:") {
            nativeReasons[String(context.dropFirst("native:".count))] = reason
        }
        let id = session.id.rawValue.uuidString
        CockpitOrchestrationLog.logger.notice(
            "codex fallback (\(context, privacy: .public)) \(id, privacy: .public): \(reason, privacy: .public)",
        )
    }
}

extension CockpitRootView {
    static let codexAppServerMaximumCharacters = 32000
    static let cliCommandReason = "Schrägstrich-Befehl wirkt nur in der CLI, nicht als Zug"
    static let blockedGoalReplyReason = "Nutzerantwort an ein blockiertes Ziel ohne Koordinator-Auftrag"
    static let noCodexBackendReason = "kein App-Server-Backend (TUI ohne Lease)"
    static let reattachingCodexBackendReason = "App-Server-Backend wird neu angebunden"

    /// `/compact`, `/goal resume` and the like are CLI commands; as `turn/start` input they would be words.
    static func isCodexCLICommand(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("/")
    }

    /// A native record typed only as a marked fallback names its reason in the receipt (TC#268 P6).
    static func typedSubmissionDetail(_ intentID: String) -> String {
        CodexTypedFallbacks.nativeReasons.removeValue(forKey: intentID).map {
            "Getippt (markierter Fallback: \($0)); native Annahme noch offen."
        } ?? "Eingegeben; native Annahme noch offen."
    }

    func noteCodexTypedFallback(context: String, session: WorkspaceSession, reason: String) {
        CodexTypedFallbacks.record(context: context, session: session, reason: reason)
    }

    func noteCodexNativeTypedFallback(
        _ record: NativeInstructionRecord, session: WorkspaceSession, reason: String,
    ) async {
        noteCodexTypedFallback(context: "native:\(record.receipt.intentID)", session: session, reason: reason)
        if FirstBriefHolds.delegationID(record) != nil {
            await noteTypedBrief(record, reason: reason)
        }
    }

    /// The app-server refuses a turn on a paused, finished or limited goal (`requireDeliverableGoal`); the
    /// typed lane always reached it, so it stays a marked fallback instead of waiting forever. Only
    /// `.userReply` reactivates a blocked goal and it needs a coordinator task; without one it is typed too.
    func codexGoalFallbackReason(
        _ context: OrchestrationSessionContext, asUser: Bool, hasTask: Bool,
    ) async throws -> String? {
        guard let threadID = context.identity.threadID, let commands = sessionCommands,
              let goal = try await commands.readThreadGoal(accountID: context.identity.accountID, threadID: threadID)
        else { return nil }
        switch goal.state {
        case .active:
            return nil
        case .blocked:
            return asUser && !hasTask ? Self.blockedGoalReplyReason : nil
        case .paused, .complete, .usageLimited, .budgetLimited:
            return "Ziel \(goal.state.rawValue): der App-Server nimmt dort keinen Zug an"
        }
    }

    /// A tile that holds a session server or a retained managed backend waits for its reattachment
    /// instead of being typed into; only a tile without any backend falls back to typing.
    func codexBackendExpected(_ session: WorkspaceSession) -> Bool {
        CockpitPersistentTerminals.hasSessionServer(for: session)
            || CockpitPersistentTerminals.needsManagedBackendReattachment(
                for: session, process: runtimeStore.runtime(for: session.id)?.lifecycle.existingProcessIdentity,
            )
    }

    /// Returns a bound, non-terminal Codex/DeepSeek app-server context, reattaching an existing
    /// backend first. Returns nil for a legacy local TUI without a lease (measured on codex-cli
    /// 0.174.0: a second app-server hits `already has an active writer`).
    func ensureCodexAppServerContext(for session: WorkspaceSession) async -> OrchestrationSessionContext? {
        guard !session.isClaudeSession, !session.isOpenCodeSession,
              let threadID = session.threadID, !threadID.isEmpty else { return nil }
        if let existing = boundCodexAppServerContext(for: session, threadID: threadID) {
            return existing
        }
        guard let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.isRunning else { return nil }
        await reattachCodexBackend(for: session, runtime: runtime)
        return boundCodexAppServerContext(for: session, threadID: threadID)
    }

    private func reattachCodexBackend(for session: WorkspaceSession, runtime: WorkspaceSessionRuntime) async {
        if CockpitPersistentTerminals.hasSessionServer(for: session) {
            try? await superviseRetainedCodexSession(session)
        } else if let process = runtime.lifecycle.existingProcessIdentity,
                  CockpitPersistentTerminals.needsManagedBackendReattachment(for: session, process: process) {
            if await reattachRetainedCodexBackend(session) {
                try? await superviseRetainedCodexSession(session)
            }
        } else if let connector = orchestrationConnector,
                  let existing = try? await connector.existingTerminalConnection(
                      accountID: session.accountID, sessionID: session.id,
                      historyAccountID: session.effectiveHistoryAccountID,
                  ), existing.preservesSessionOnDetach,
                  workspaceSessions.contains(where: {
                      $0.id == session.id && RuntimeSwitchSourceBinding($0) == RuntimeSwitchSourceBinding(session)
                          && $0.effectiveHistoryAccountID == session.effectiveHistoryAccountID
                  }), runtimeStore.runtime(for: session.id) === runtime, runtime.lifecycle.isRunning {
            CockpitPersistentTerminals.noteConnection(existing, for: session)
            try? await superviseRetainedCodexSession(session)
        }
    }

    private func boundCodexAppServerContext(
        for session: WorkspaceSession, threadID: String,
    ) -> OrchestrationSessionContext? {
        guard let context = orchestration?.currentContext(forSession: session.id), !context.usesTerminalInput,
              context.identity.sessionID == session.id, context.identity.accountID == session.accountID,
              context.identity.projectID == session.projectID, context.identity.threadID == threadID,
              context.workingDirectory == URL(fileURLWithPath: session.path),
              context.permissions == session.permissions else { return nil }
        return context
    }

    /// Shared Codex/DeepSeek app-server delivery (`turn/start` or `turn/steer`) for queued inputs,
    /// notes, continuations, new goals, supervised CLI and P7 (`CockpitSessionInputs`).
    func deliverCodexTextOverAppServer(
        _ text: String, actionID: UUID = UUID(), to session: WorkspaceSession, asUser: Bool = false,
        stillWanted: (@MainActor () -> Bool)? = nil,
    ) async -> CodexAppServerDeliveryOutcome {
        if let early = codexTextPrecheck(text, to: session, stillWanted: stillWanted) {
            return early
        }
        guard let controller = orchestration else {
            return .fallback(reason: "kein Orchestration-Controller verbunden")
        }
        guard let context = await ensureCodexAppServerContext(for: session) else {
            return codexBackendExpected(session)
                ? .deferred(reason: Self.reattachingCodexBackendReason)
                : .fallback(reason: Self.noCodexBackendReason)
        }
        guard let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.isRunning else {
            return .deferred(reason: "Session läuft nicht")
        }
        let validate = codexTextValidator(
            session: session, context: context, runtime: runtime, asUser: asUser, stillWanted: stillWanted,
        )
        return await dispatchCodexText(
            text, actionID: actionID, controller: controller, context: context, asUser: asUser, validate: validate,
        )
    }

    private func codexTextPrecheck(
        _ text: String, to session: WorkspaceSession, stillWanted: (@MainActor () -> Bool)?,
    ) -> CodexAppServerDeliveryOutcome? {
        guard !session.isClaudeSession, !session.isOpenCodeSession else {
            return .fallback(reason: "keine Codex-/DeepSeek-Session")
        }
        guard stillWanted?() ?? true else { return .deferred(reason: "Eingabe wird nicht mehr gebraucht") }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .deferred(reason: "leerer Text")
        }
        guard text.count <= Self.codexAppServerMaximumCharacters else {
            return .fallback(reason: "Text überschreitet 32.000 Zeichen für App-Server")
        }
        guard !Self.isCodexCLICommand(text) else { return .fallback(reason: Self.cliCommandReason) }
        return session.threadID?.isEmpty == false ? nil : .fallback(reason: "noch keine Thread-ID gebunden")
    }

    private func codexTextValidator(
        session: WorkspaceSession, context: OrchestrationSessionContext, runtime: WorkspaceSessionRuntime,
        asUser: Bool, stillWanted: (@MainActor () -> Bool)?,
    ) -> @MainActor @Sendable () async throws -> Void {
        let process = runtime.lifecycle.existingProcessIdentity
        let binding = RuntimeSwitchSourceBinding(session)
        return {
            guard stillWanted?() ?? true, !CockpitGlobalStopPolicy.shared.isStopped, !scopeStopped(session),
                  let current = workspaceSessions.first(where: { $0.id == session.id }),
                  RuntimeSwitchSourceBinding(current) == binding, current.permissions == session.permissions,
                  orchestration?.currentContext(forSession: session.id) == context,
                  runtimeStore.runtime(for: current.id) === runtime, runtime.lifecycle.isRunning,
                  runtime.lifecycle.existingProcessIdentity == process else { throw SessionInputNotWanted() }
            if !asUser {
                try CockpitAccountWorkReserve.shared.requireWork(current.accountID)
            }
        }
    }

    private func dispatchCodexText(
        _ text: String, actionID: UUID, controller: OrchestrationController, context: OrchestrationSessionContext,
        asUser: Bool, validate: @escaping @MainActor @Sendable () async throws -> Void,
    ) async -> CodexAppServerDeliveryOutcome {
        let began = CodexTransportBegan()
        let prepare: @MainActor @Sendable (OrchestrationDeliveryTarget) async throws -> Void = { _ in
            try await validate()
            began.value = true
        }
        do {
            try await validate()
            let hasTask = controller.state.tasks.contains {
                !$0.isArchived && $0.responsibleSession == context.identity
            }
            if let reason = try await codexGoalFallbackReason(context, asUser: asUser, hasTask: hasTask) {
                return .fallback(reason: reason)
            }
            let receipt: OrchestrationDeliveryReceipt = if asUser, hasTask {
                try await controller.deliverNativeUserInstruction(
                    text, actionID: actionID, context: context,
                    prepareTransport: prepare, authorize: { try await validate() },
                )
            } else {
                try await controller.deliverNativePeerInstruction(
                    text, actionID: actionID, context: context,
                    prepareTransport: prepare, authorize: { try await validate() },
                )
            }
            guard receipt.hasTurnID, !receipt.turnID.isEmpty else {
                return .unconfirmed(reason: "App-Server lieferte keine turnID")
            }
            return .accepted(turnID: receipt.turnID)
        } catch {
            return Self.codexTextFailure(error, transportBegan: began.value)
        }
    }

    /// Once the transport began, the outcome is unknown: it is never retried and never typed.
    static func codexTextFailure(_ error: Error, transportBegan: Bool) -> CodexAppServerDeliveryOutcome {
        if transportBegan {
            return .unconfirmed(reason: "Zustellung über den App-Server ungeklärt (\(error))")
        }
        switch error {
        case is SessionInputNotWanted, is CancellationError:
            return .deferred(reason: "Eingabe wird nicht mehr gebraucht")
        case let error as OrchestrationError where error == .unavailable:
            return .fallback(reason: "App-Server nicht verfügbar (unavailable)")
        case let error as OrchestrationError where error == .notManaged:
            // Another delivery owns this thread right now: wait for it instead of typing past it.
            return .deferred(reason: "Eine andere Zustellung an diese Session läuft")
        default:
            return .deferred(reason: error.localizedDescription)
        }
    }
}
