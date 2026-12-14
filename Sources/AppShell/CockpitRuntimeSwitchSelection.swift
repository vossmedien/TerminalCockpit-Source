import CoreDomain
import Foundation
import SessionFeature

extension CockpitRootView {
    /// Only the single-session picker and model badge call this user path; automatic switches do not pin.
    func executeUserRuntimeSwitch(
        _ request: PendingSessionHandoff, to target: SessionRuntimeTarget, options: RuntimeSwitchOptions,
        work: CockpitGlobalStopPermit?, held configuration: CockpitStoppedConfigurationPermit?,
    ) async -> Bool {
        guard let source = workspaceSessions.first(where: { $0.id == request.current.id }),
              RuntimeSwitchSourceBinding(source) == RuntimeSwitchSourceBinding(request.current) else {
            CockpitOrchestrationLog.logger.notice("runtime preview rejected: picker source no longer matches workspace")
            showSessionError(RuntimeSwitchPreviewError.sourceChanged)
            return false
        }
        let current = request.runtimeTarget
        do {
            try requireUserRuntimeConfiguration(work: work, held: configuration)
            if let preview = options.preparedPreview {
                try await validateRuntimeSwitchPreview(preview, source: source, target: target, options: options)
            }
            if !options.copiesToNewSession, !options.startsNewSession,
               try await configureInactiveUserSelection(source, current: current, target: target, authorize: {
                   try requireUserRuntimeConfiguration(work: work, held: configuration)
               }) {
                return true
            }
            guard let allowed = work else { throw CockpitGlobalStopPolicyError.workBlocked }
            try await applyUserRuntimeSwitch(
                source,
                request: request,
                target: target,
                options: options,
                permit: allowed,
            )
            return true
        } catch {
            // The coordinator's rollback decides whether the source runs again; no second restart here.
            showSessionError(error)
            return false
        }
    }

    private func requireUserRuntimeConfiguration(
        work: CockpitGlobalStopPermit?, held: CockpitStoppedConfigurationPermit?,
    ) throws {
        let policy = CockpitGlobalStopPolicy.shared
        if let work {
            try policy.requireWorkAllowed(work)
        } else if let held {
            try policy.requireStoppedConfiguration(held)
        } else {
            throw CockpitGlobalStopPolicyError.workBlocked
        }
    }

    private func applyUserRuntimeSwitch(
        _ source: WorkspaceSession, request: PendingSessionHandoff, target: SessionRuntimeTarget,
        options: RuntimeSwitchOptions, permit: CockpitGlobalStopPermit,
    ) async throws {
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        if options.copiesToNewSession {
            try await createIndependentHandoff(
                from: source,
                request: request,
                target: target,
                preview: options.preparedPreview,
            )
            return
        }
        try await performRuntimeSwitch(
            source,
            request: request,
            from: request.runtimeTarget,
            to: target,
            options: options,
        )
        // This existing option installs/focuses a separate tile and retains its source.
        if options.startsNewSession, request.runtimeTarget.provider != .claude, target.provider != .claude {
            return
        }
        var expected = target
        expected.reasoningEffort = expected.reasoningEffort ?? source.reasoning
        guard let updated = workspaceSessions.first(where: { $0.id == source.id }),
              updated.runtimeTarget(deepSeekAccountIDs: request.deepSeekAccountIDs) == expected else {
            throw NativeControlError("Die gewählte Zielkonfiguration ist noch nicht bestätigt.")
        }
        await rememberUserRuntimeSelection(updated, target: target)
    }

    func rememberUserRuntimeSelection(_ session: WorkspaceSession, target: SessionRuntimeTarget) async {
        await rememberBulkModelChoice(session, changes: .init(
            provider: target.provider, accountID: target.accountID, model: target.model,
            reasoningEffort: target.reasoningEffort,
        )) {}
    }

    private func configureInactiveUserSelection(
        _ source: WorkspaceSession, current: SessionRuntimeTarget, target: SessionRuntimeTarget,
        authorize globalAuthorize: @escaping @MainActor @Sendable () throws -> Void,
    ) async throws -> Bool {
        let stopped = scopeStopped(source) || CockpitGlobalStopPolicy.shared.isStopped
        let kind = RuntimeSwitchKind(from: current, to: target)
        if kind == .account, current.provider == .codex, target.provider == .codex,
           runtimeStore.runtime(for: source.id)?.lifecycle.isRunning != true {
            try CockpitNativeThreadMutation.begin(source.id)
            defer { CockpitNativeThreadMutation.end(source.id) }
            let scope = CockpitScopeStopLatch.shared.state
            let configured = try await configureStoppedAccount(
                source, target: target, permissions: source.permissions, authorize: {
                    try globalAuthorize()
                    guard CockpitScopeStopLatch.shared.state == scope else {
                        throw CockpitScopeStopError.scopeStopped
                    }
                },
            )
            await rememberUserRuntimeSelection(configured, target: target)
            return true
        }
        if stopped, kind != .model, kind != .none {
            throw NativeControlError(
                "Die Session ist gestoppt. Setze zuerst die ursprüngliche Session ausdrücklich fort, "
                    + "danach kannst du den Anbieter oder Account wechseln.",
            )
        }
        guard kind == .model || kind == .none,
              runtimeStore.runtime(for: source.id)?.lifecycle.isRunning != true else { return false }
        let scope = CockpitScopeStopLatch.shared.state
        let authorize: @MainActor @Sendable () throws -> Void = {
            try globalAuthorize()
            guard CockpitScopeStopLatch.shared.state == scope else { throw CockpitScopeStopError.scopeStopped }
        }
        let models = await loadRuntimeModels(target.accountID)
        try authorize()
        guard models.contains(where: {
            $0.id == target.model && (target.reasoningEffort.map($0.efforts.contains) ?? true)
        }) else { throw NativeControlError("Modell/Denkstufe für diesen Account ist nicht bestätigt.") }
        let configured = try await configureInactiveModel(source, target: target, authorize: authorize)
        await rememberUserRuntimeSelection(configured, target: target)
        projectNotice = ProjectNotice(title: "Modellwahl gespeichert", message: "Die Session bleibt gestoppt.")
        return true
    }

    /// Save a same-account model selection on an inactive original; no Goal, start or stop release.
    func configureInactiveModel(
        _ source: WorkspaceSession, target: SessionRuntimeTarget,
        authorize: @escaping @MainActor @Sendable () throws -> Void,
    ) async throws -> WorkspaceSession {
        try await requireRuntimeSwitchSourceReady(source)
        try CockpitNativeThreadMutation.begin(source.id)
        defer { CockpitNativeThreadMutation.end(source.id) }
        let runtime = runtimeStore.runtime(for: source.id)
        let state = runtime?.lifecycle.state
        let check = { @MainActor (expected: WorkspaceSession) throws in
            try authorize()
            guard !Task.isCancelled, self.runtimeStore.runtime(for: source.id) === runtime,
                  runtime?.lifecycle.state == state, self.allowsStoppedAccountInspection(expected),
                  self.workspaceSessions.contains(where: {
                      $0.projectID == expected.projectID && $0.effectiveHistoryAccountID == expected
                          .effectiveHistoryAccountID
                          && RuntimeSwitchSourceBinding($0) == RuntimeSwitchSourceBinding(expected)
                  }) else { throw RuntimeSwitchPreviewError.sourceChanged }
        }
        try check(source)
        guard target.accountID == source.accountID,
              target.provider == runtimeSwitchRequest(for: source).runtimeTarget.provider
        else { throw RuntimeSwitchPreviewError.sourceChanged }
        let updated = source.withConfiguredModel(target.model, reasoning: target.reasoningEffort ?? source.reasoning)
        runtimeStore.invalidateStoppedLaunch(source.id)
        replaceWorkspaceSession(updated)
        do {
            guard await persistSessionsAndTiles() else { throw SessionCommandUIError.persistenceUnavailable }
            try check(updated)
        } catch {
            if workspaceSessions
                .contains(where: { RuntimeSwitchSourceBinding($0) == RuntimeSwitchSourceBinding(updated) }),
                allowsStoppedAccountInspection(updated) {
                replaceWorkspaceSession(source)
                _ = await persistSessionsAndTiles()
            }
            throw error
        }
        runtime?.updateDescriptor(updated)
        return updated
    }
}
