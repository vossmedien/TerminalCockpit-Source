import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature

extension CockpitRootView {
    func applyBulkSession(
        _ id: SessionID, changes: BulkRuntimeControlRequest, permit: CockpitGlobalStopPermit,
        transition: CockpitAccountSwitchTransition? = nil, bindingOnly: Bool = false,
        authorize: @escaping @MainActor @Sendable () throws -> Void = {},
        policyVersionWillChange: () -> Void,
    ) async throws -> BulkRuntimeControlReceipt {
        let policy = CockpitGlobalStopPolicy.shared
        try policy.requireWorkAllowed(permit)
        try authorize()
        let source = try bulkRuntimeSource(id, changes: changes)
        let request = runtimeSwitchRequest(for: source)
        let current = request.runtimeTarget, resolver = runtimeControlResolver
        let (target, effective) = try await bulkRuntimeTarget(
            changes, from: current, resolver: resolver, origin: request.originAccountID,
        )
        let permissions = codexLeadPermissions(
            source.id, requested: effective.permissions(from: source.permissions),
            forCodex: target.provider != .claude,
        )
        guard RuntimeSwitchKind(from: current, to: target) != .none || effective.changesPermissions else {
            return try await unchangedBulkSession(
                source, changes: effective, current: current, target: target, authorize: authorize,
                policyVersionWillChange: policyVersionWillChange,
            )
        }
        // Only the saved binding starts nothing: a tile that ran meanwhile took the live switch.
        do {
            try await performBulkSessionChanges(
                source, changes: effective, target: target, permissions: permissions, permit: permit,
                transition: transition, bindingOnly: bindingOnly, authorize: authorize,
            )
        } catch {
            return await bulkSessionFailure(
                id, source: source, current: current, target: target, error: error, permit: permit,
                bindingOnly: bindingOnly, authorize: authorize,
            )
        }
        let confirmed = workspaceSessions.first { $0.id == id }
        let observed = confirmed?.runtimeTarget(deepSeekAccountIDs: request.deepSeekAccountIDs)
        await finishAppliedBulkSession(
            source: source, confirmed: confirmed, observed: observed, target: target,
            changes: effective, policyVersionWillChange: policyVersionWillChange,
        )
        let outcome: BulkRuntimeControlReceipt.Outcome = observed == target && confirmed?.permissions == permissions
            ? .applied : .unconfirmed("Zielkonfiguration nicht bestätigt.")
        return .init(subject: .session(id), outcome: outcome, source: current, target: target, observed: observed)
    }

    private func finishAppliedBulkSession(
        source: WorkspaceSession, confirmed: WorkspaceSession?, observed: SessionRuntimeTarget?,
        target: SessionRuntimeTarget, changes: BulkRuntimeControlRequest, policyVersionWillChange: () -> Void,
    ) async {
        guard let confirmed, observed == target else { return }
        CockpitOpenCodeTurnLimit.endEpisode(source)
        await rememberBulkModelChoice(
            confirmed, changes: changes, policyVersionWillChange: policyVersionWillChange,
        )
    }

    /// A global stop must never be undone by the bulk wrapper's recovery, and a closed tile must not
    /// be started by it: only an open or running original can have started a target.
    private func bulkSessionFailure(
        _ id: SessionID, source: WorkspaceSession, current: SessionRuntimeTarget, target: SessionRuntimeTarget,
        error: Error, permit: CockpitGlobalStopPermit, bindingOnly: Bool,
        authorize: @escaping @MainActor @Sendable () throws -> Void,
    ) async -> BulkRuntimeControlReceipt {
        let restoresOnFailure = !bindingOnly || runtimeStore.runtime(for: id)?.lifecycle.isRunning == true
        if restoresOnFailure, current.provider == .claude, CockpitGlobalStopPolicy.shared.isCurrent(permit),
           !Task.isCancelled, bulkRuntimeSessions.contains(where: { $0.id == id }), (try? authorize()) != nil {
            await recoverOriginalClaudeAfterSwitch(source, permit: permit, authorize: authorize)
        }
        return .init(
            subject: .session(id), outcome: .unconfirmed(error.localizedDescription), source: current, target: target,
        )
    }

    func bulkRuntimeSource(_ id: SessionID, changes: BulkRuntimeControlRequest) throws -> WorkspaceSession {
        guard let source = workspaceSessions.first(where: { $0.id == id }) else {
            throw SessionAccountTransferError(.sourceValidation, "Die ursprüngliche Session ist nicht mehr vorhanden.")
        }
        // A closed tile (no visible tile, no running process) is switched on its saved binding; only
        // a running one keeps its own, interrupting path. The target is resolved here either way, so
        // an unusable account or provider fails before anything is written.
        if !bulkRuntimeSessions.contains(where: { $0.id == id }) {
            guard runtimeStore.runtime(for: id)?.lifecycle.isRunning != true else {
                throw SessionAccountTransferError(
                    .sourceValidation, "Diese Kachel läuft; sie wechselt nur über ihren laufenden Prozess.",
                )
            }
            let request = runtimeSwitchRequest(for: source)
            _ = try changes.target(
                from: request.runtimeTarget,
                resolver: runtimeControlResolver,
                origin: request.originAccountID,
            )
        }
        return source
    }

    private func performBulkSessionChanges(
        _ source: WorkspaceSession, changes: BulkRuntimeControlRequest,
        target: SessionRuntimeTarget, permissions: SessionPermissionConfiguration, permit: CockpitGlobalStopPermit,
        transition: CockpitAccountSwitchTransition?, bindingOnly: Bool,
        authorize: @escaping @MainActor @Sendable () throws -> Void,
    ) async throws {
        let request = runtimeSwitchRequest(for: source)
        let authorizeWork: @MainActor @Sendable () throws -> Void = {
            try authorize()
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        }
        if try await configureStoppedBulkAccount(
            source, current: request.runtimeTarget, target: target, permissions: permissions,
            permit: permit, transition: transition, authorize: authorize,
        ) {
            return
        }
        // A closed tile has nothing to interrupt; its binding is saved, never started.
        if try await configureClosedBulkSession(
            source, current: request.runtimeTarget, target: target, permissions: permissions,
            permit: permit, transition: transition, bindingOnly: bindingOnly, authorize: authorize,
        ) {
            return
        }
        if RuntimeSwitchKind(from: request.runtimeTarget, to: target) != .none {
            let options = try await prepareBulkSessionSwitch(
                source, binding: RuntimeSwitchSourceBinding(source), request: request, target: target, permit: permit,
            )
            try authorize()
            if RuntimeSwitchKind(from: request.runtimeTarget, to: target) == .model,
               runtimeStore.runtime(for: source.id)?.lifecycle.isRunning != true {
                _ = try await configureInactiveModel(source, target: target, authorize: authorizeWork)
            } else {
                try await performRuntimeSwitch(
                    source, request: request, from: request.runtimeTarget, to: target, options: options,
                    recordsManualModelChoice: changes.recordsManualModelChoice, transition: transition,
                    authorize: authorizeWork,
                )
            }
        }
        if changes.changesPermissions {
            try await applyBulkPermissions(
                source, request: request, target: target, permissions: permissions, permit: permit,
                authorize: authorize,
            )
        }
    }

    /// The permissions of a batch belong to the target it just confirmed, never to a stale binding.
    private func applyBulkPermissions(
        _ source: WorkspaceSession, request: PendingSessionHandoff, target: SessionRuntimeTarget,
        permissions: SessionPermissionConfiguration, permit: CockpitGlobalStopPermit,
        authorize: @escaping @MainActor @Sendable () throws -> Void,
    ) async throws {
        guard let updated = workspaceSessions.first(where: { $0.id == source.id }),
              updated.runtimeTarget(deepSeekAccountIDs: request.deepSeekAccountIDs) == target else {
            throw OrchestrationError.stale
        }
        try await applySessionPermissionSwitch(updated, to: permissions, policy: .interruptActiveTurn) {
            try authorize()
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        }
    }

    private func configureStoppedBulkAccount(
        _ source: WorkspaceSession, current: SessionRuntimeTarget, target: SessionRuntimeTarget,
        permissions: SessionPermissionConfiguration, permit: CockpitGlobalStopPermit,
        transition: CockpitAccountSwitchTransition?,
        authorize: @escaping @MainActor @Sendable () throws -> Void,
    ) async throws -> Bool {
        guard current.provider == .codex, target.provider == .codex, current.accountID != target.accountID,
              runtimeStore.runtime(for: source.id)?.lifecycle.isRunning != true else { return false }
        try CockpitNativeThreadMutation.begin(source.id)
        defer { CockpitNativeThreadMutation.end(source.id) }
        _ = try await configureStoppedAccount(
            source, target: target, permissions: permissions, transition: transition,
            authorize: {
                try authorize()
                try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            },
        )
        return true
    }

    private func prepareBulkSessionSwitch(
        _ source: WorkspaceSession, binding: RuntimeSwitchSourceBinding, request: PendingSessionHandoff,
        target: SessionRuntimeTarget, permit: CockpitGlobalStopPermit,
    ) async throws -> RuntimeSwitchOptions {
        let policy = CockpitGlobalStopPolicy.shared
        let models = await loadRuntimeModels(target.accountID)
        try policy.requireWorkAllowed(permit)
        try requireBulkModel(target, models: models)
        try validateBulkSource(binding)
        var options = RuntimeSwitchOptions(policy: .interruptActiveTurn)
        // Same-thread model selection already has native binding guards. It transfers no
        // history and must not depend on optional paginated handoff-history APIs.
        if RuntimeSwitchKind(from: request.runtimeTarget, to: target) == .model {
            return options
        }
        // Native account transfers retain history; only a new-session handoff needs a summary.
        if request.runtimeTarget.provider == .codex, target.provider == .codex,
           request.runtimeTarget.accountID != target.accountID {
            return options
        }
        // This immediate handoff captures the archive after stopping its sole writer. A reviewed
        // sheet preview still uses its revision guard; stopping a live CLI can flush new records.
        if source.isClaudeSession, target.provider != .claude {
            return options
        }
        // An OpenCode or Antigravity tile has no Codex thread to preview; its handover is read once at the switch.
        if source.isOpenCodeSession || source.isAntigravitySession {
            return options
        }
        let preview = try await prepareRuntimeSwitchPreview(request, target: target, options: options)
        try policy.requireWorkAllowed(permit)
        try await validateRuntimeSwitchPreview(preview, source: source, target: target, options: options)
        try policy.requireWorkAllowed(permit)
        try validateBulkSource(binding)
        options.preparedPreview = preview
        return options
    }

    private func validateBulkSource(_ binding: RuntimeSwitchSourceBinding) throws {
        // A tile closed during an await still exists in the workspace; its saved binding must match.
        guard let fresh = workspaceSessions.first(where: { $0.id == binding.sessionID }),
              RuntimeSwitchSourceBinding(fresh) == binding else {
            throw NativeControlError("Die Sessionbindung wurde inzwischen geändert oder geschlossen.")
        }
    }

    /// A switch that names the provider but no model takes the target provider's own standard. The
    /// source's model does not exist there, so inheriting it failed every request without `model`.
    func bulkRuntimeTarget(
        _ changes: BulkRuntimeControlRequest, from current: SessionRuntimeTarget,
        resolver: RuntimeControlResolver, origin: AccountID?,
    ) async throws -> (target: SessionRuntimeTarget, changes: BulkRuntimeControlRequest) {
        let resolved = try changes.target(from: current, resolver: resolver, origin: origin)
        guard resolved.provider != current.provider, changes.model == nil else { return (resolved, changes) }
        let models = await loadRuntimeModels(resolved.accountID)
        guard let standard = RuntimeProviderCatalog.standardModel(for: resolved.provider, models: models)
        else { return (resolved, changes) }
        var adopted = changes
        adopted.adoptStandard(standard)
        return try (adopted.target(from: current, resolver: resolver, origin: origin), adopted)
    }

    func requireBulkModel(_ target: SessionRuntimeTarget, models: [RuntimeModelChoice]) throws {
        guard models.contains(where: {
            $0.id == target.model && (target.reasoningEffort.map($0.efforts.contains) ?? true)
        }) else {
            throw NativeControlError("Modell/Denkstufe für den Zielaccount nicht bestätigt; kein Ersatzmodell gewählt.")
        }
    }
}
