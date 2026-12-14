import ClaudeCLIAdapter
import CodexAPI
import CoreDomain
import Foundation
import SessionFeature
import TerminalAPI

/// How a switch is carried out where the user has a choice.
struct RuntimeSwitchOptions: Equatable {
    var policy: SessionHandoffTurnPolicy = .waitForCompletion
    /// A separate tile receives a snapshot; the source is never switched or interrupted.
    var copiesToNewSession = false
    /// Another account of the same provider: start a new session with a summary instead of moving
    /// the thread.
    var startsNewSession = false
    var leavesTargetStopped = false
    var preparedPreview: RuntimeSwitchPreview?
}

extension CockpitRootView {
    /// The one switch for every session: the kind follows from where it runs and where it should
    /// run (ADR 0025). Each kind uses the existing native path for its providers.
    func executeRuntimeSwitch(
        _ request: PendingSessionHandoff, to target: SessionRuntimeTarget, options: RuntimeSwitchOptions,
    ) {
        pendingSessionHandoff = nil
        let policy = CockpitGlobalStopPolicy.shared
        let work = policy.workPermit()
        let held = try? policy.stoppedConfigurationPermit()
        Task {
            let manual = CockpitResourceComposition.shared.manualStarts.insert(request.current.id).inserted
            defer {
                if manual {
                    CockpitResourceComposition.shared.manualStarts.remove(request.current.id)
                }
            }
            let protectsLead = !options.copiesToNewSession && isProjectLeadTile(request.current.id)
                && CockpitProjectLeadUpkeepMemory.aligned.insert(request.current.id).inserted
            let confirmed = await executeUserRuntimeSwitch(
                request,
                to: target,
                options: options,
                work: work,
                held: held,
            )
            if protectsLead, !confirmed {
                CockpitProjectLeadUpkeepMemory.aligned.remove(request.current.id)
            }
        }
    }

    func performRuntimeSwitch(
        _ original: WorkspaceSession, request originalRequest: PendingSessionHandoff,
        from current: SessionRuntimeTarget, to target: SessionRuntimeTarget, options: RuntimeSwitchOptions,
        recordsManualModelChoice _: Bool = true,
        transition: CockpitAccountSwitchTransition? = nil,
        modelAuthorization: CockpitModelSwitchAuthorization? = nil,
        authorize: @escaping @MainActor @Sendable () throws -> Void = {},
    ) async throws {
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        let authorize = { @MainActor @Sendable in
            try authorize()
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            try CockpitScopeStopLatch.shared.requireAllowed(session: original.id, project: original.projectID)
            try Task.checkCancellation()
        }
        let kind = RuntimeSwitchKind(from: current, to: target)
        guard kind != .none else { return }
        try await requireRuntimeSwitchSourceReady(original)
        // A removed worktree no longer stops the switch: it continues in the project folder.
        let (source, request) = try await relocatedForMissingDirectory(original, request: originalRequest)
        try authorize()
        // "Neue Session mit Zusammenfassung" adds a separate tile and keeps the source: not a switch (ADR 0025).
        if options.startsNewSession, kind == .account, current.provider == target.provider,
           current.provider != .claude {
            try await performNewSessionHandoff(
                request, targetAccountID: target.accountID, policy: options.policy,
                context: options.preparedPreview?.context, authorize: authorize,
            )
            return
        }
        try await performTransactionalRuntimeSwitch(
            source, from: current, to: target, options: options,
            transition: transition, modelAuthorization: modelAuthorization, authorize: authorize,
        )
    }

    /// Claude keeps its conversation: the tile stops and resumes the same session with the new
    /// model and effort. The old process's ready report is dropped first: it names the same
    /// conversation, and a pending handover typed into the starting process would lose characters.
    func relaunchClaude(
        _ source: WorkspaceSession, model: String, effort: String,
        authorize: @escaping @MainActor @Sendable () throws -> Void = {},
    ) async throws {
        if source.model != model || source.reasoning != effort {
            try await delegateRuntimeSwitch(source, to: .init(
                provider: .claude, accountID: source.accountID, model: model, reasoningEffort: effort,
            ), policy: .interruptActiveTurn, authorize: authorize)
            return
        }
        let permit = try scopeWorkPermit(source.id, source.projectID)
        try authorize()
        try requireClaudeRelaunch(source, permit: permit)
        if let runtime = runtimeStore.runtime(for: source.id), runtime.lifecycle.isRunning {
            // A switch that cuts a turn off goes on with it, as a restart does.
            if sidebarActivity(for: source).isBusy {
                CockpitTurnContinuation.cutOff.insert(source.id.rawValue)
            }
            try await runtime.lifecycle.stop()
        }
        try authorize()
        try requireClaudeRelaunch(source, permit: permit)
        ClaudeUsageBridge.clearStatusLine(forTile: source.id.rawValue)
        let updated = source.withConfiguredModel(model, reasoning: effort)
        replaceWorkspaceSession(updated)
        do {
            guard await persistSessionsAndTiles() else { throw SessionCommandUIError.persistenceUnavailable }
            try authorize()
            try requireClaudeRelaunch(updated, permit: permit)
            let outcome = try await restoreClaudeSessionResult(
                updated, focusAfterRestore: false, permitsFreshStart: false,
                authorizeLaunch: {
                    try authorize()
                    try requireClaudeRelaunch(updated, permit: permit)
                },
            )
            _ = try outcome.requireClaudeLaunch()
            try authorize()
            try requireClaudeRelaunch(updated, permit: permit)
        } catch {
            try await rollBackClaudeRelaunch(source, updated: updated)
            throw error
        }
    }

    /// Only our unchanged stopped target may roll back. Never start a runtime from rollback.
    private func rollBackClaudeRelaunch(_ source: WorkspaceSession, updated: WorkspaceSession) async throws {
        guard claudeRelaunchMatches(updated), runtimeStore.runtime(for: source.id)?.lifecycle.isRunning != true
        else { return }
        replaceWorkspaceSession(source)
        runtimeStore.runtime(for: source.id)?.updateDescriptor(source)
        runtimeStore.invalidateStoppedLaunch(source.id)
        guard await persistSessionsAndTiles() else { throw SessionCommandUIError.persistenceUnavailable }
    }

    func claudeRelaunchMatches(_ expected: WorkspaceSession) -> Bool {
        workspaceSessions.contains {
            RuntimeSwitchSourceBinding($0) == RuntimeSwitchSourceBinding(expected)
                && $0.projectID == expected.projectID && $0.historyAccountID == expected.historyAccountID
                && $0.instructions == expected.instructions && $0.computerUsePolicy == expected.computerUsePolicy
        }
    }

    func requireClaudeRelaunch(_ expected: WorkspaceSession, permit: CockpitGlobalStopPermit) throws {
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        try CockpitScopeStopLatch.shared.requireAllowed(session: expected.id, project: expected.projectID)
        try CockpitAccountWorkReserve.shared.requireWork(expected.accountID)
        guard !Task.isCancelled else { throw CancellationError() }
        guard claudeRelaunchMatches(expected) else {
            throw NativeControlError("Die Claude-Zielbindung wurde inzwischen geändert oder geschlossen.")
        }
    }

    /// Recovery retains the original conversation and authorization; it never substitutes a fresh chat.
    func recoverOriginalClaudeAfterSwitch(
        _ source: WorkspaceSession, permit: CockpitGlobalStopPermit,
        authorize: @escaping @MainActor @Sendable () throws -> Void = {},
    ) async {
        guard CockpitRuntimeSwitchTransactions.permitsRestore(source.id) else { return }
        do {
            try authorize()
            try requireClaudeRelaunch(source, permit: permit)
            _ = try await restoreClaudeSessionResult(
                source, focusAfterRestore: false, permitsFreshStart: false,
                authorizeLaunch: {
                    try authorize()
                    try requireClaudeRelaunch(source, permit: permit)
                },
            )
        } catch {
            CockpitOrchestrationLog.logger.notice("Original Claude recovery remains unconfirmed; no fresh start")
        }
    }

    func restoredClaudeConfiguration(
        _ session: WorkspaceSession, sessionID: UUID, canResume: Bool,
    ) async throws -> TerminalLaunchConfiguration {
        try await ClaudeSessionSupport.configuration(
            sessionID: sessionID, resume: canResume, directory: URL(fileURLWithPath: session.path),
            model: session.model, effort: session.reasoning == "Standard" ? nil : session.reasoning,
            permissions: session.permissions, name: "\(session.project) · \(session.session)",
            accountID: session.accountID, tileID: session.id, isProjectLead: isProjectLeadTile(session.id),
            isWorker: isWorkerTile(session.id), taskClass: workerTaskClass(session.id),
        )
    }

    func startRestoredClaudeRuntime(
        _ restored: WorkspaceSession, runtime: WorkspaceSessionRuntime, configuration: TerminalLaunchConfiguration,
        stillWanted: (@MainActor (WorkspaceSession) -> Bool)?,
        replacementReceipt: WorkspaceSessionReplacementReceipt? = nil,
        authorize: @escaping @MainActor @Sendable () async throws -> Void,
    ) async throws {
        try await runtime.replaceDescriptor(
            restored, configuration: configuration, stillWanted: stillWanted,
            replacementReceipt: replacementReceipt, authorizeLaunch: {
                try await authorize()
                guard runtimeStore.runtime(for: restored.id) === runtime, !runtime.lifecycle.isRunning else {
                    throw NativeControlError("Die ursprüngliche gestoppte Claude-Runtime wurde ersetzt.")
                }
            },
        )
    }
}

extension WorkspaceRestoreOutcome {
    /// A skipped/failed restore must never let a descriptor-only comparison report a completed switch.
    func requireClaudeLaunch() throws -> WorkspaceSession {
        switch self {
        case let .restored(session): return session
        case let .failed(failure): throw NativeControlError(failure.message)
        case .skipped: throw NativeControlError("Claude-Neustart wurde nicht ausgeführt; Wechsel unbestätigt.")
        }
    }
}
