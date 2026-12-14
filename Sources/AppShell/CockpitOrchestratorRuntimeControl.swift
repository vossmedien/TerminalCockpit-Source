import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature

extension CockpitRootView {
    /// The switch request for a session without the sheet: its thread when it has one, its provider's
    /// accounts and the former Codex account of a Claude tile.
    func runtimeSwitchRequest(for session: WorkspaceSession) -> PendingSessionHandoff {
        let reference = session.isClaudeSession ? nil : modelSwitchReference(for: session)
        return PendingSessionHandoff(
            current: session, reference: reference, targetAccounts: [],
            sourceIsActive: reference?.status.isActivelyRunning ?? false,
            originAccountID: CockpitProviderOrigins.origin(for: session.id)?.accountID,
            deepSeekAccountIDs: Set(accountController.accounts.filter { $0.usageProvider == .deepseek }.map(\.id)),
        )
    }

    /// `laufzeit_wechseln` for one session: resolve and validate the target, switch, and confirm what
    /// actually runs afterwards.
    func controlRuntime(_ session: WorkspaceSession, action: OrchestratorAction) async throws -> String {
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        let request = runtimeSwitchRequest(for: session)
        let current = request.runtimeTarget
        let permissions = try action.requestedPermissions(preserving: session.permissions)
        let target = try await controlRuntimeTarget(action, current: current, origin: request.originAccountID)
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        guard orchestration?.state.settings.mode == .steer else {
            throw NativeControlError("Die Steuerfreigabe wurde inzwischen geändert.")
        }
        // The target lookup awaited a catalog refresh; a tile closed or switched meanwhile stays as it is.
        guard let fresh = workspaceSessions.first(where: { $0.id == session.id }),
              RuntimeSwitchSourceBinding(fresh) == RuntimeSwitchSourceBinding(session)
        else { throw NativeControlError("Die Session wurde inzwischen geändert oder geschlossen.") }
        do {
            try await performRuntimeSwitch(
                fresh, request: runtimeSwitchRequest(for: fresh), from: current, to: target,
                options: .init(policy: .interruptActiveTurn),
            )
        } catch {
            if current.provider == .claude {
                await recoverOriginalClaudeAfterSwitch(fresh, permit: permit)
            }
            throw error
        }
        try await applyControlledPermissions(
            session.id,
            action: action,
            permissions: permissions,
            target: target,
            deepSeekAccountIDs: request.deepSeekAccountIDs,
            permit: permit,
        )
        return try confirmedRuntimeControl(
            session, current: current, target: target, permissions: permissions,
            deepSeekAccountIDs: request.deepSeekAccountIDs,
        )
    }

    private func confirmedRuntimeControl(
        _ session: WorkspaceSession, current: SessionRuntimeTarget, target: SessionRuntimeTarget,
        permissions: SessionPermissionConfiguration, deepSeekAccountIDs: Set<AccountID>,
    ) throws -> String {
        guard let updated = workspaceSessions.first(where: { $0.id == session.id }) else {
            throw NativeControlError("Die Session ist nach dem Wechsel nicht mehr verfügbar.")
        }
        let now = updated.runtimeTarget(deepSeekAccountIDs: deepSeekAccountIDs)
        guard now.provider == target.provider, now.accountID == target.accountID, now.model == target.model,
              now.reasoningEffort == target.reasoningEffort, updated.permissions == permissions else {
            throw NativeControlError("Wechsel nicht vollständig bestätigt.")
        }
        if !updated.isClaudeSession {
            rememberNativeControlSelection(updated)
        }
        let kind = RuntimeSwitchKind(from: current, to: target)
        return "\(session.project) · \(session.session): \(RuntimeProviderCatalog.title(target.provider)), "
            + "\(updated.account), \(target.model)/\(target.reasoningEffort ?? "–"); "
            + (kind == .provider ? "Übergabe mit Ziel und Verlauf." : "derselbe Verlauf erhalten.")
    }

    private func applyControlledPermissions(
        _ id: SessionID, action: OrchestratorAction, permissions: SessionPermissionConfiguration,
        target: SessionRuntimeTarget, deepSeekAccountIDs: Set<AccountID>, permit: CockpitGlobalStopPermit,
    ) async throws {
        guard action.sandboxMode != nil || action.approvalPolicy != nil else { return }
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        guard let changed = workspaceSessions.first(where: { $0.id == id }),
              changed.runtimeTarget(deepSeekAccountIDs: deepSeekAccountIDs) == target else {
            throw OrchestrationError.stale
        }
        try await applySessionPermissionSwitch(changed, to: permissions, policy: .interruptActiveTurn) {
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            guard orchestration?.state.settings.mode == .steer else {
                throw OrchestrationError.permissionChanged
            }
        }
    }

    func controlRuntimeTarget(
        _ action: OrchestratorAction, current: SessionRuntimeTarget, origin: AccountID?,
    ) async throws -> SessionRuntimeTarget {
        let resolver = runtimeControlResolver
        let resolved: (provider: RuntimeProviderID, accountID: AccountID)
        do {
            resolved = try resolver.resolve(
                provider: action.provider, account: action.account, current: current, origin: origin,
            )
        } catch let failure as RuntimeControlResolver.Failure {
            throw NativeControlError(failure.message)
        }
        let keepsProvider = resolved.provider == current.provider
        let model = action.model ?? (keepsProvider ? current.model : nil)
        let effort = action.reasoning ?? (keepsProvider ? current.reasoningEffort : nil)
        if resolved.provider == .claude {
            await modelCatalogController.load(accountID: resolved.accountID)
            return try claudeRuntimeTarget(
                account: resolved.accountID, model: model, effort: effort, current: keepsProvider ? current.model : nil,
            )
        }
        let selection = try await controlModel(
            OrchestratorAction(kind: .switchRuntime, model: model, reasoning: effort), account: resolved.accountID,
        )
        return .init(
            provider: resolved.provider, accountID: resolved.accountID, model: selection.model,
            reasoningEffort: selection.reasoningEffort,
        )
    }
}

extension CockpitRootView {
    /// The coordinator keeps its own switch paths; `laufzeit_wechseln` maps onto them: a Claude
    /// provider or account starts a Claude conversation, otherwise account and model move natively.
    var runtimeControlResolver: RuntimeControlResolver {
        let base = RuntimeControlResolver.addingOpenCode(
            accountController.accounts.map {
                .init(
                    id: $0.id, alias: $0.alias, provider: $0.usageProvider == .deepseek ? .deepSeek : .codex,
                    isUsable: $0.status.permitsSessionCreation,
                )
            } + ClaudeAccountsController.shared.accounts.map {
                .init(id: $0.id, alias: $0.alias, provider: .claude, isUsable: true)
            },
        )
        let agy = AntigravityAccountsController.shared.accounts.map {
            RuntimeControlResolver.Account(id: $0.id, alias: $0.alias, provider: .antigravity, isUsable: true)
        }
        return RuntimeControlResolver(accounts: RuntimeControlResolver.addingAntigravity(
            base,
            antigravityAccounts: agy,
        ))
    }

    /// Claude's models come from the account's catalog; an unnamed model falls back to the bulk default.
    /// The tile's `current` model stays valid, as Claude Code already runs it.
    func claudeRuntimeTarget(
        account: AccountID, model: String?, effort: String?, current: String? = nil,
    ) throws -> SessionRuntimeTarget {
        let claudeModel = model ?? Self.bulkClaudeModel
        guard claudeModel == current
            || ClaudeModelCatalog.contains(claudeModel, state: modelCatalogController.state(for: account)) else {
            throw NativeControlError("Das Modell \(claudeModel) gibt es für Claude Code nicht.")
        }
        let claudeEffort = effort ?? Self.bulkClaudeEffort
        guard RuntimeProviderCatalog.claudeEfforts.contains(claudeEffort) else {
            throw NativeControlError("Die Denkstufe \(claudeEffort) gibt es für Claude Code nicht.")
        }
        return .init(provider: .claude, accountID: account, model: claudeModel, reasoningEffort: claudeEffort)
    }

    func coordinatorAction(for action: OrchestratorAction) -> OrchestratorAction {
        guard action.kind == .switchRuntime else { return action }
        let provider = action.provider.flatMap { try? RuntimeControlResolver.provider(named: $0) }
        let toClaude = provider == .claude || claudeControlAccount(action.account) != nil
        let claudeAccount = toClaude ? (action.account ?? "claude") : nil
        return OrchestratorAction(
            kind: toClaude || action.account != nil ? .switchAccount : .switchModel,
            account: claudeAccount ?? action.account, model: action.model, reasoning: action.reasoning,
            sandboxMode: action.sandboxMode, approvalPolicy: action.approvalPolicy,
        )
    }
}
