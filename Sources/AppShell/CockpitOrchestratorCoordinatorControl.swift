import AccountFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature

extension CockpitRootView {
    /// Runs after the coordinator's response turn completed, so its own account can be moved
    /// without cancelling the chat request or throwing away the existing conversation.
    func controlCoordinator(
        _ action: OrchestratorAction, isManualConfiguration: Bool = false,
    ) async throws -> String {
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        if action.kind == .switchAccount, namesClaudeCoordinator(action.account) {
            return try await moveCoordinatorToClaude(action)
        }
        let (orchestration, wasRunning) = try await prepareCoordinatorControl(manual: isManualConfiguration)
        defer {
            if isManualConfiguration {
                orchestration.endCoordinatorTransfer()
            }
        }
        let settings = orchestration.state.settings
        let revision = orchestration.coordinatorTransferRevision
        let preflight: (ManagedAccountProfile, SessionPermissionConfiguration, SessionModelSelection)
        do {
            preflight = try await coordinatorControlPreflight(action, isManualConfiguration: isManualConfiguration)
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        } catch {
            if isManualConfiguration, let revision,
               orchestration.coordinatorTransferRevision == revision, orchestration.state.settings == settings {
                await finishCoordinatorControl(orchestration, wasRunning: wasRunning, permit: permit)
            }
            throw error
        }
        let (target, permissions, selection) = preflight
        if Self.coordinatorSwitchOpensNewConversation(orchestration.state.settings) {
            try await moveClaudeCoordinator(action, accountID: target.id, selection: selection, permit: permit)
            await finishCoordinatorControl(orchestration, wasRunning: wasRunning, permit: permit)
            return "Orchestrator: \(target.alias), \(selection.model)/\(selection.reasoningEffort); neues Gespräch."
        }
        if !isManualConfiguration {
            try await beginActionCoordinatorTransfer(orchestration)
        }
        try await configureControlledCoordinator(
            action, to: target.id, selection: selection,
            permissions: permissions, permit: permit, isManualConfiguration: isManualConfiguration,
            originalSettings: settings, wasRunning: wasRunning,
        )
        return "Orchestrator: \(target.alias), \(selection.model)/\(selection.reasoningEffort); Gespräch erhalten."
    }

    private func coordinatorControlPreflight(
        _ action: OrchestratorAction, isManualConfiguration: Bool,
    ) async throws -> (ManagedAccountProfile, SessionPermissionConfiguration, SessionModelSelection) {
        guard let orchestration, let source = orchestration.state.settings.orchestratorAccountID else {
            throw NativeControlError("Der Orchestrator hat keinen verbundenen Codex-Account.")
        }
        let target = try action.kind == .switchAccount ? controlAccount(action.account)
            : controlAccount(source.rawValue.uuidString)
        let permissions = try action.requestedPermissions(
            preserving: orchestration.state.settings.coordinatorPermissions ?? .restrictiveFallback,
        )
        let selection = try await coordinatorControlModel(
            action, target: target.id, source: source, thread: orchestration.state.settings.orchestratorThreadID,
            isManualConfiguration: isManualConfiguration,
        )
        return (target, permissions, selection)
    }

    private func finishCoordinatorControl(
        _ controller: OrchestrationController, wasRunning: Bool, permit: CockpitGlobalStopPermit,
    ) async {
        controller.endCoordinatorTransfer()
        if orchestration === controller, wasRunning, CockpitGlobalStopPolicy.shared.isCurrent(permit) {
            await controller.resume()
        }
    }

    private func prepareCoordinatorControl(manual: Bool) async throws -> (OrchestrationController, Bool) {
        guard let orchestration, sessionCommands != nil else {
            throw NativeControlError("Der Orchestrator hat keinen verbundenen Codex-Account.")
        }
        let wasRunning = !orchestration.isPaused
        if manual {
            try await beginManualCoordinatorTransfer(orchestration)
        }
        return (orchestration, wasRunning)
    }

    private func beginManualCoordinatorTransfer(_ controller: OrchestrationController) async throws {
        guard await controller.beginCoordinatorTransfer(waitsForCurrentChat: true) else {
            throw NativeControlError("Ein Orchestrator-Accountwechsel läuft bereits.")
        }
    }

    private func beginActionCoordinatorTransfer(_ controller: OrchestrationController) async throws {
        guard await controller.beginCoordinatorTransfer(afterCompletedChat: true) else {
            throw NativeControlError("Ein Orchestrator-Accountwechsel läuft bereits.")
        }
    }

    /// A coordinator without a Codex thread to carry starts a new conversation on the target account: a
    /// Claude one (unless it still restores its original Codex thread) and an OpenCode one, whose session
    /// ID a Codex target cannot open (TC#151 review).
    static func coordinatorSwitchOpensNewConversation(_ settings: OrchestrationSettings) -> Bool {
        switch settings.modelStrategy.selection?.effectiveProvider {
        case .claudeCode: !coordinatorThreadNeedsNativeRestore(settings)
        case .openCode: true
        case .codex, nil: false
        }
    }

    /// This only selects native validation. Neither a UUID nor a cached thread ID proves ownership.
    static func coordinatorThreadNeedsNativeRestore(_ settings: OrchestrationSettings) -> Bool {
        settings.modelStrategy.selection?.effectiveProvider == .claudeCode
            && settings.orchestratorThreadID.map { !$0.isEmpty && !$0.hasPrefix("claude-code-coordinator-") } == true
    }

    private func restoreControlledCoordinatorThread(
        _ settings: OrchestrationSettings, permit: CockpitGlobalStopPermit, isManualConfiguration: Bool,
    ) async throws {
        guard let controller = orchestration, let connector = orchestrationConnector,
              let account = settings.orchestratorAccountID,
              let thread = settings.orchestratorThreadID else { throw OrchestrationError.notManaged }
        let authorize: @Sendable () async throws -> Void = { @MainActor in
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            guard orchestration === controller, controller.state.settings == settings,
                  controller.isPaused, isManualConfiguration || settings.mode == .steer else {
                throw OrchestrationError.stale
            }
        }
        try await authorize()
        try await connector.bindCoordinatorHistory(
            accountID: account, historyAccountID: settings.orchestratorHistoryAccountID ?? account,
            authorize: authorize,
        )
        try await connector.restoreCoordinatorThread(
            accountID: account, threadID: thread,
            permissions: settings.coordinatorPermissions ?? .restrictiveFallback, authorize: authorize,
        )
        try await authorize()
        // Strict resume owns a native writer. Release it before the existing isolated configure
        // path opens that same thread; the verified identity and durable context remain unchanged.
        try await connector.closeCoordinator(accountID: account)
        try await authorize()
    }

    private func moveClaudeCoordinator(
        _ action: OrchestratorAction, accountID: AccountID,
        selection: SessionModelSelection, permit: CockpitGlobalStopPermit,
    ) async throws {
        guard let orchestration else { throw OrchestrationError.unavailable }
        // Claude's or OpenCode's identifier is not a Codex thread. Preserve the journal and let the existing
        // settings path close its writer and start a fresh native conversation.
        var settings = orchestration.state.settings
        settings.orchestratorAccountID = accountID
        settings.orchestratorThreadID = nil
        settings.orchestratorHistoryAccountID = nil
        if action.sandboxMode != nil || action.approvalPolicy != nil {
            settings.coordinatorPermissions = try action.requestedPermissions(
                preserving: settings.coordinatorPermissions ?? .restrictiveFallback,
            )
        }
        settings.modelStrategy.selection = .init(
            model: selection.model, reasoningEffort: selection.reasoningEffort, provider: .codex,
        )
        settings.routineModel = settings.modelStrategy.selection
        guard await orchestration.updateSettings(settings, authorize: {
            try await MainActor.run { try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit) }
        }) else { throw NativeControlError("Die Orchestrator-Konfiguration wurde nicht gespeichert.") }
        guard orchestration.state.settings.orchestratorAccountID == accountID,
              orchestration.state.settings.modelStrategy.selection == settings.modelStrategy.selection
        else { throw NativeControlError("Die Orchestrator-Konfiguration wurde inzwischen geändert.") }
    }

    private func configureControlledCoordinator(
        _ action: OrchestratorAction, to target: AccountID,
        selection: SessionModelSelection, permissions: SessionPermissionConfiguration,
        permit: CockpitGlobalStopPermit, isManualConfiguration: Bool,
        originalSettings: OrchestrationSettings, wasRunning: Bool,
    ) async throws {
        do {
            guard let source = originalSettings.orchestratorAccountID else { throw OrchestrationError.notManaged }
            let thread = originalSettings.orchestratorThreadID
            if Self.coordinatorThreadNeedsNativeRestore(originalSettings) {
                try await restoreControlledCoordinatorThread(
                    originalSettings, permit: permit, isManualConfiguration: isManualConfiguration,
                )
            }
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            let current = orchestration?.state.settings.modelStrategy.selection
            if source != target || current?.model != selection.model
                || current?.reasoningEffort != selection.reasoningEffort {
                try await configureCoordinatorThread(
                    thread, from: source, to: target, selection: selection, permit: permit,
                )
            }
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            if action.sandboxMode != nil || action.approvalPolicy != nil {
                try await updateControlledCoordinatorPermissions(
                    account: target, thread: thread, permissions: permissions, permit: permit,
                    isManualConfiguration: isManualConfiguration,
                )
            }
            try await adoptControlledCoordinator(
                from: source, to: target, thread: thread, selection: selection,
                permissions: action.sandboxMode != nil || action.approvalPolicy != nil ? permissions : nil,
            )
        } catch {
            orchestration?.endCoordinatorTransfer()
            // Keep a failed account transition paused; never restart the former billing account.
            throw error
        }
        if let orchestration {
            await finishCoordinatorControl(orchestration, wasRunning: wasRunning, permit: permit)
        }
    }

    private func adoptControlledCoordinator(
        from source: AccountID, to target: AccountID, thread: String?, selection: SessionModelSelection,
        permissions: SessionPermissionConfiguration?,
    ) async throws {
        guard let orchestration else { throw NativeControlError("Der Orchestrator ist nicht verbunden.") }
        try await orchestration.adoptTransferredCoordinator(
            from: source, to: target, threadID: thread,
            model: .init(model: selection.model, reasoningEffort: selection.reasoningEffort, provider: .codex),
            afterCompletedChat: true, permissions: permissions,
        )
    }

    private func coordinatorControlModel(
        _ action: OrchestratorAction, target: AccountID, source: AccountID, thread: String?,
        isManualConfiguration: Bool,
    ) async throws -> SessionModelSelection {
        guard let orchestration else { throw NativeControlError("Der Orchestrator ist nicht verbunden.") }
        let current = orchestration.state.settings.modelStrategy.selection
        let selection = try await controlModel(.init(
            kind: action.kind, model: action.model ?? current?.model,
            reasoning: action.reasoning ?? current?.reasoningEffort,
        ), account: target)
        guard isManualConfiguration || orchestration.state.settings.mode == .steer,
              orchestration.state.settings.orchestratorAccountID == source,
              orchestration.state.settings.orchestratorThreadID == thread,
              orchestration.state.settings.modelStrategy.selection == current else {
            throw NativeControlError("Die Orchestrator-Konfiguration wurde inzwischen geändert.")
        }
        return selection
    }

    private func configureCoordinatorThread(
        _ thread: String?, from source: AccountID, to target: AccountID, selection: SessionModelSelection,
        permit: CockpitGlobalStopPermit,
    ) async throws {
        guard let thread, let sessionCommands else { return }
        await sessionCommands.bindThreadHistory(
            accountID: source, threadID: thread,
            historyAccountID: orchestration?.state.settings.orchestratorHistoryAccountID ?? source,
        )
        if source != target {
            _ = try await sessionCommands.transferThread(
                thread, from: source, to: target, turnPolicy: .interruptActiveTurn, modelSelection: selection,
                allowsNativeGoalRecreation: false,
                stopSource: {
                    guard let orchestrationConnector else { throw OrchestrationError.unavailable }
                    try await orchestrationConnector.closeCoordinator(accountID: source)
                },
                authorize: { @MainActor in try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit) },
            )
        } else {
            // This coordinator's isolated runtime owns the writer even while its loop is paused.
            // Release that writer before the existing isolated settings transaction resumes it.
            guard let orchestrationConnector else { throw OrchestrationError.unavailable }
            try await orchestrationConnector.closeCoordinator(accountID: source)
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            try await sessionCommands.configureNativeThreadModel(
                accountID: source,
                threadID: thread,
                selection: selection,
            )
        }
    }
}
