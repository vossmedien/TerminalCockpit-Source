import AccountFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature

struct NativeControlError: LocalizedError {
    let message: String
    init(_ message: String) {
        self.message = message
    }

    var errorDescription: String? {
        message
    }
}

extension CockpitRootView {
    /// `origin` is nil for a user's own request; `asking` is the session "diese" refers to.
    func performNativeControl(
        _ action: OrchestratorAction, origin: SessionID?, asking: SessionID? = nil, context: ActionContext? = nil,
    ) async throws -> String {
        guard origin == nil, orchestration?.state.settings.mode == .steer else {
            throw NativeControlError("Diese Steuerung braucht einen direkten Nutzerauftrag und den Modus Steuern.")
        }
        try requireScheduledNativeControl(action, context: context)
        if action.kind == .setAccountReserve || action.kind == .setFallbackGroup {
            return try await configureAccountControl(
                action, scheduledRun: context?.scheduledRun, authorizeEffect: context?.authorizeEffect,
            )
        }
        let coordinatorOnly = action.session?.lowercased() == "orchestrator"
        let sessions = coordinatorOnly ? []
            : try nativeControlTargets(
                action.session, includesClaude: action.kind == .switchRuntime, asking: asking,
            )
        try requireControlTargets(sessions, action: action, context: context)
        var receipts: [String] = []
        var failed = false
        for original in sessions {
            try Task.checkCancellation()
            guard let session = windowRegistry.hotSession(for: original.id) else {
                throw NativeControlError("Die Zielsession ist inzwischen nicht mehr verfügbar.")
            }
            do {
                try await receipts.append(nativeControlReceipt(session, action: action, context: context))
            } catch {
                receipts.append("\(session.project) · \(session.session): \(error.localizedDescription)")
                failed = true
            }
        }
        if coordinatorOnly || ["alle", "all"].contains(action.session?.lowercased() ?? "") {
            failed = await controlCoordinatorIfAsked(action, receipts: &receipts) || failed
        }
        guard !receipts.isEmpty else { throw NativeControlError("Keine passende Steueraktion ausgeführt.") }
        if failed {
            throw NativeControlError(receipts.joined(separator: "\n"))
        }
        return receipts.joined(separator: "\n")
    }

    private func requireControlTargets(
        _ sessions: [WorkspaceSession], action: OrchestratorAction, context: ActionContext?,
    ) throws {
        if [.resumeGoal, .reopenSession].contains(action.kind), sessions.count != 1 {
            throw NativeControlError("Fortsetzung braucht genau eine gebundene Originalsession.")
        }
        try CockpitScheduledOrchestratorExecution.requirePauseTarget(
            sessions,
            action: action,
            run: context?.scheduledRun,
        )
        try CockpitScheduledOrchestratorExecution.requireGoalResumeTarget(
            sessions,
            action: action,
            run: context?.scheduledRun,
        )
        try CockpitScheduledOrchestratorExecution.requireModelSwitchTarget(
            sessions,
            action: action,
            run: context?.scheduledRun,
        )
    }

    private func nativeControlReceipt(
        _ session: WorkspaceSession, action: OrchestratorAction, context: ActionContext?,
    ) async throws -> String {
        switch action.kind {
        case .resumeGoal where context?.scheduledRun != nil:
            guard let context else { throw SessionInputNotWanted() }
            return try await queueScheduledGoalResumeForCoordinator(session, action: action, context: context)
        case .pauseSession where context?.scheduledRun != nil:
            return try await pauseScheduledNativeSession(session, context: context)
        case .switchModel where context?.scheduledRun != nil:
            guard let context else { throw SessionInputNotWanted() }
            return try await switchScheduledNativeModel(session, action: action, context: context)
        case .switchRuntime:
            return try await controlRuntime(session, action: action)
        case .reopenSession:
            return try await reopenSessionForCoordinator(session, action: action)
        default:
            return try await controlNativeSession(session, action: action)
        }
    }

    /// Account and model switches also move the coordinator for "alle" or "orchestrator"; true on failure.
    private func controlCoordinatorIfAsked(_ action: OrchestratorAction, receipts: inout [String]) async -> Bool {
        guard [.switchAccount, .switchModel, .switchRuntime].contains(action.kind) else { return false }
        do {
            try await receipts.append(controlCoordinator(coordinatorAction(for: action)))
            return false
        } catch {
            receipts.append("Orchestrator: \(error.localizedDescription)")
            return true
        }
    }

    /// Never pick the first of several similarly named sessions, including two of one project.
    func nativeControlTargets(
        _ reference: String?, includesClaude: Bool = false, asking: SessionID? = nil,
    ) throws -> [WorkspaceSession] {
        if ["diese", "this"].contains(reference?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""),
           let asking, let session = windowRegistry.hotSession(for: asking),
           includesClaude || session.providerDescriptor.supportsCodexGoalProtocol {
            return [session]
        }
        let eligible = workspaceSessions.filter {
            includesClaude || $0.providerDescriptor.supportsCodexGoalProtocol
        }
        let visibleIDs = Set(workspaceTiles.visibleSessions(in: workspaceSessions).map(\.id))
        let name = reference?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        if name == "alle" || name == "all" {
            return eligible
                .filter { visibleIDs.contains($0.id) || runtimeStore.runtime(for: $0.id)?.lifecycle.isRunning == true }
        }
        let exact = eligible.filter {
            $0.id.rawValue.uuidString.lowercased() == name || $0.threadID?.lowercased() == name
        }
        let matches = exact.isEmpty ? eligible.filter {
            visibleIDs.contains($0.id)
                && ("\($0.project) · \($0.session)".lowercased() == name || $0.project.lowercased() == name)
        } : exact
        guard !name.isEmpty, matches.count == 1 else {
            throw NativeControlError("Session nicht eindeutig. Bitte die genaue Kachel-ID aus dem Bestand verwenden.")
        }
        return matches
    }

    func controlAccount(_ reference: String?) throws -> ManagedAccountProfile {
        let name = reference?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let matches = accountController.accounts.filter {
            $0.id.rawValue.uuidString.lowercased() == name || $0.alias.lowercased() == name
        }
        guard !name.isEmpty, matches.count == 1, let account = matches.first else {
            throw NativeControlError(
                "Account nicht eindeutig. Bitte einen vorhandenen Account mit exaktem Namen oder ID nennen.",
            )
        }
        return account
    }

    func controlModel(_ action: OrchestratorAction, account: AccountID) async throws -> SessionModelSelection {
        guard let model = action.model, let reasoning = action.reasoning else {
            throw NativeControlError("Modell und Denkstufe fehlen; nichts umgestellt.")
        }
        await modelCatalogController.load(accountID: account, forceRefresh: true)
        guard case let .available(catalog) = modelCatalogController.state(for: account),
              catalog.visibleModels.contains(where: {
                  $0.model == model && $0.reasoningOptions.contains { $0.effort == reasoning }
              }) else {
            throw NativeControlError("Modell und Denkstufe sind für den Zielaccount nicht bestätigt.")
        }
        return .init(model: model, reasoningEffort: reasoning)
    }

    private func controlNativeSession(_ session: WorkspaceSession, action: OrchestratorAction) async throws -> String {
        guard let reference = modelSwitchReference(for: session), let sessionCommands else {
            throw NativeControlError("Kein erreichbarer nativer Thread für diese Session.")
        }
        let name = "\(session.project) · \(session.session)"
        switch action.kind {
        case .switchAccount, .switchModel:
            return try await switchNativeAccountOrModel(session, reference: reference, action: action)
        case .resumeGoal:
            return try await queueGoalResumeForCoordinator(session, action: action)
        case .pauseSession:
            // A pause cuts the running turn off, so the tile's own running delivery refuses it as
            // well (SPAR-AC-9, #159): closing the gap `close_tile`/pause left open.
            if let reason = runningDeliveryReason(of: session.id, sessionPath: session.path) {
                throw NativeControlError("\(reason) Pause abgelehnt; die Auslieferung läuft.")
            }
            try await sessionCommands.pauseForWorkReserve(accountID: session.accountID, threadID: reference.threadID)
            let receipt = try await interruptRunningTurn(session)
            return "\(name): Goal pausiert. \(receipt.detail)"
        default:
            throw NativeControlError("Keine native Session-Steueraktion.")
        }
    }

    private func switchNativeAccountOrModel(
        _ session: WorkspaceSession, reference: ProjectSessionReference, action: OrchestratorAction,
    ) async throws -> String {
        if action.kind == .switchAccount, let claude = claudeControlAccount(action.account) {
            return try await handNativeSessionToClaude(session, reference: reference, account: claude, action: action)
        }
        let account = try action.kind == .switchAccount ? controlAccount(action.account)
            : controlAccount(session.accountID.rawValue.uuidString)
        guard account.status.permitsSessionCreation, account.usageProvider != .deepseek else {
            throw NativeControlError("Der Zielaccount ist für diesen Codex-Thread nicht verfügbar.")
        }
        let selection = try await controlModel(.init(
            kind: action.kind, model: action.model ?? session.model,
            reasoning: action.reasoning ?? session.reasoning,
        ), account: account.id)
        try requireCurrentNativeControl(session)
        if account.id != session.accountID {
            let request = PendingSessionHandoff(
                current: session, reference: reference, targetAccounts: [],
                sourceIsActive: reference.status.isActivelyRunning,
            )
            _ = try await performThreadTransfer(
                request, targetAccountID: account.id, modelSelection: selection,
                allowsNativeGoalRecreation: false,
            )
        } else if session.model != selection.model || session.reasoning != selection.reasoningEffort {
            try await applySessionModelSwitch(
                session,
                reference: reference,
                selection: selection,
                policy: .interruptActiveTurn,
            )
        }
        guard let updated = windowRegistry.hotSession(for: session.id),
              updated.threadID == session.threadID, updated.accountID == account.id,
              updated.model == selection.model, updated.reasoning == selection.reasoningEffort else {
            throw NativeControlError("Native Umstellung nicht vollständig bestätigt.")
        }
        rememberNativeControlSelection(updated)
        return "\(session.project) · \(session.session): \(account.alias), "
            + "\(selection.model)/\(selection.reasoningEffort); derselbe Thread erhalten."
    }

    func rememberNativeControlSelection(_ session: WorkspaceSession) {
        CockpitLastSessionSettings.remember(.init(
            accountID: session.accountID, model: session.model, reasoningEffort: session.reasoning,
            permissions: session.permissions, memory: session.memory,
        ), for: session.projectID)
    }

    private func requireCurrentNativeControl(_ session: WorkspaceSession) throws {
        guard orchestration?.state.settings.mode == .steer,
              let current = windowRegistry.hotSession(for: session.id),
              RuntimeSwitchSourceBinding(current) == RuntimeSwitchSourceBinding(session) else {
            throw NativeControlError("Die Steuerfreigabe oder Session wurde inzwischen geändert.")
        }
    }
}
