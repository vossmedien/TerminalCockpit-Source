import ClaudeCLIAdapter
import CoreDomain
import Foundation
import PersistenceAPI
import TerminalAPI

extension CockpitRootView {
    /// Starts a Claude Code session in a new tile, from the new-session sheet or its quick start;
    /// full access maps to bypassing Claude's permission prompts.
    func startClaudeSession(_ choice: ClaudeSessionChoice) {
        let directory = SessionWorkingDirectoryPath.canonicalURL(choice.workingDirectory)
        guard let project = sessionProject(for: directory) else {
            showSessionErrorMessage(String(
                localized: "Das Startverzeichnis gehört zu keinem registrierten Projekt.",
                bundle: .main,
            ))
            return
        }
        CockpitLastSessionSettings.remember(.init(
            accountID: choice.accountID, model: choice.model, reasoningEffort: choice.effort,
            permissions: choice.permissions, memory: .disabled, provider: CockpitLastSessionSettings.claudeProvider,
        ), for: project.id)
        let resolvedMode: NativeAgentMode = if choice.agentMode != .standard {
            choice.agentMode
        } else if let staged = CockpitSessionAgentModes.shared.takeDirectStart(accountID: choice.accountID) {
            staged.mode
        } else {
            choice.startsInPlan ? .plan : .standard
        }
        Task {
            do {
                _ = try await launchClaudeSession(
                    choice, directory: directory, project: project, agentMode: resolvedMode,
                )
            } catch {
                showSessionError(error)
            }
        }
    }

    /// Starts a Claude Code session in a new tile and returns the tile. `manualStart` marks a start the
    /// user made himself, which may use a Claude API account and asks for its workspace; the task-first
    /// sheet reserves the tile ID, so `reservedSessionID` alone does not distinguish user and worker.
    func launchClaudeSession(
        _ choice: ClaudeSessionChoice, directory: URL, project: PersistedProject, focuses: Bool = true,
        firstMessage: String? = nil, reservedSessionID: SessionID? = nil, manualStart: Bool = false,
        agentMode: NativeAgentMode? = nil,
        authorizeLaunch: (@MainActor () throws -> Void)? = nil,
        authorizeAsyncLaunch: (@MainActor @Sendable () async throws -> Void)? = nil,
    ) async throws -> SessionID {
        let permit = try scopeWorkPermit(reservedSessionID, project.id)
        let sessionID = UUID(), tileID = reservedSessionID ?? SessionID()
        let manual = manualStart || (focuses && reservedSessionID == nil)
        CockpitResourceComposition.shared.manualStarts.formUnion(manual ? [tileID] : [])
        defer { CockpitResourceComposition.shared.manualStarts.subtract(manual ? [tileID] : []) }
        _ = try reservedSessionID.map { try claimReservedWorkerID($0) }
        var installed = false
        defer { releaseClaudeTile(tileID, installed: installed, resetMode: agentMode != nil) }
        prepareClaudeAgentMode(agentMode, startsInPlan: choice.startsInPlan, for: tileID)
        let title = "Claude · \(ClaudeSessionSupport.title(for: choice.model))"
        let configuration = try await claudeTileConfiguration(
            choice, sessionID: sessionID, directory: directory, name: "\(project.name) · \(title)", tileID: tileID,
        )
        let session = WorkspaceSession(
            id: tileID, threadID: sessionID.uuidString.lowercased(), projectID: project.id,
            accountID: choice.accountID, project: project.name, session: title,
            account: ClaudeAccountsController.shared.account(choice.accountID)?.alias
                ?? ClaudeSessionSupport.accountName,
            model: choice.model, reasoning: choice.effort, permissions: choice.permissions,
            path: directory.path, activity: .starting,
            transcript: [.init(text: "$ claude --model \(choice.model)", tone: .accent)],
            provider: .claude,
        )
        let authorize = resourceLaunchAuthorization(
            choice.accountID, sessionID: reservedSessionID, projectID: project.id, permit: permit,
            additional: authorizeLaunch,
        )
        try authorize()
        try await installClaudeSession(
            session, configuration: configuration, focuses: focuses, firstMessage: firstMessage,
            authorizeLaunch: authorize,
            authorizeAsyncLaunch: authorizeAsyncLaunch,
        )
        installed = true
        return tileID
    }

    private func prepareClaudeAgentMode(_ mode: NativeAgentMode?, startsInPlan: Bool, for tileID: SessionID) {
        if let mode {
            CockpitSessionAgentModes.shared.set(mode, for: tileID)
        } else if startsInPlan {
            CockpitSessionAgentModes.shared.set(.plan, for: tileID)
        }
    }

    private func releaseClaudeTile(_ tileID: SessionID, installed: Bool, resetMode: Bool) {
        guard !installed else { return }
        if resetMode {
            CockpitSessionAgentModes.shared.set(nil, for: tileID)
        }
        windowRegistry.release(tileID, for: currentWindowID)
    }

    /// A worker start of a delegation that named this Claude API account may take it (`startWorker`).
    private func claudeTileConfiguration(
        _ choice: ClaudeSessionChoice, sessionID: UUID, directory: URL, name: String, tileID: SessionID,
    ) async throws -> TerminalLaunchConfiguration {
        try await ClaudeAPISessionSupport.startingAuthorized(tile: tileID, account: choice.accountID) {
            try await ClaudeSessionSupport.configuration(
                sessionID: sessionID, resume: false, directory: directory, model: choice.model, effort: choice.effort,
                permissions: choice.permissions, name: name, accountID: choice.accountID,
                tileID: tileID, startsInPlan: choice.startsInPlan, isProjectLead: isProjectLeadTile(tileID),
                isWorker: choice.isWorker || isWorkerTile(tileID), placesWorker: choice.isWorker,
                taskClass: workerTaskClass(tileID),
            )
        }
    }

    private func installClaudeSession(
        _ session: WorkspaceSession,
        configuration: TerminalLaunchConfiguration,
        focuses: Bool,
        firstMessage: String?,
        authorizeLaunch: (@MainActor () throws -> Void)? = nil,
        authorizeAsyncLaunch: (@MainActor @Sendable () async throws -> Void)? = nil,
    ) async throws {
        guard windowRegistry.claim(session.id, for: currentWindowID) else {
            throw SessionCommandUIError.sessionOwnedByAnotherWindow
        }
        guard let runtime = runtimeStore.add(session) else {
            windowRegistry.release(session.id, for: currentWindowID)
            throw SessionCommandUIError.runtimeUnavailable
        }
        let previousTiles = workspaceTiles
        do {
            try await runtime.replaceDescriptor(
                session, configuration: configuration,
                stillWanted: { _ in Self.launchStillWanted(authorizeLaunch, kind: "claude") },
                authorizeLaunch: authorizeAsyncLaunch,
            )
            if let firstMessage {
                CockpitClaudeFirstMessages.set(firstMessage, for: session.id)
            }
            workspaceSessions.append(session)
            workspaceTiles.addVisible(session)
            guard await persistSessionsAndTiles() else { throw SessionCommandUIError.persistenceUnavailable }
            SessionGridCreationArrangement.shared.created(session, previousTiles: previousTiles)
        } catch {
            CockpitClaudeFirstMessages.set(nil, for: session.id)
            workspaceTiles = previousTiles
            workspaceSessions.removeAll { $0.id == session.id }
            await runtime.shutdown()
            runtimeStore.remove(session.id)
            windowRegistry.release(session.id, for: currentWindowID)
            throw error
        }
        if focuses {
            focus(session)
        }
        await reconcileSupervision()
    }

    /// Restores a retained console or applies the explicit Claude resume/fresh-start policy.
    /// Retained-only recovery never starts a replacement when its process is missing.
    func restoreClaudeSession(
        _ session: WorkspaceSession, focusAfterRestore: Bool,
        stillWanted: (@MainActor (WorkspaceSession) -> Bool)? = nil, continuesRestoredWork: Bool = true,
        replacementReceipt: WorkspaceSessionReplacementReceipt? = nil,
        existingRetainedOnly: Bool = false,
    ) async {
        guard stillWanted?(session) ?? true, CockpitGlobalStopPolicy.shared.workPermit() != nil else { return }
        do {
            _ = try await restoreClaudeSessionResult(
                session, focusAfterRestore: focusAfterRestore, stillWanted: stillWanted,
                continuesRestoredWork: continuesRestoredWork, replacementReceipt: replacementReceipt,
                existingRetainedOnly: existingRetainedOnly,
            )
        } catch is CancellationError {
            // Cancelling the API billing confirmation has not started a replacement process.
            windowRegistry.release(session.id, for: currentWindowID)
        } catch {
            guard stillWanted?(session) ?? true else { return }
            await handleRestorationOutcome(
                .failed(.restoreFailure(for: error)),
                for: session, focusAfterRestore: focusAfterRestore,
            )
        }
    }

    /// Successful launch only; neither model acceptance nor actual work is inferred from this result.
    func restoreClaudeSessionResult(
        _ session: WorkspaceSession, focusAfterRestore: Bool,
        stillWanted: (@MainActor (WorkspaceSession) -> Bool)? = nil, continuesRestoredWork: Bool = true,
        permitsFreshStart: Bool = true, replacementReceipt: WorkspaceSessionReplacementReceipt? = nil,
        authorizeLaunch: (@MainActor @Sendable () async throws -> Void)? = nil,
        existingRetainedOnly: Bool = false,
    ) async throws -> WorkspaceRestoreOutcome {
        guard stillWanted?(session) ?? true else { return .skipped }
        let authorize = try await authorizedClaudeRestore(session, stillWanted: stillWanted, launch: authorizeLaunch)
        guard let runtime = runtimeStore.runtime(for: session.id) ?? runtimeStore.materialize(session),
              !runtime.lifecycle.isRunning else { return .skipped }
        // A tile saved without a conversation (a provider change on a closed tile) starts a new one;
        // the configuration below passes its id, so the tile binds exactly that conversation.
        let sessionID = session.threadID.flatMap { UUID(uuidString: $0) } ?? UUID()
        if existingRetainedOnly {
            return try await restoreRetainedClaudeAPI(
                session, runtime: runtime, stillWanted: stillWanted,
                replacementReceipt: replacementReceipt, authorize: authorize,
            )
        }
        let state = await claudeResumeState(session, sessionID: sessionID)
        try await authorize()
        // A handover that never reached its first turn has no conversation to lose: it starts fresh.
        let canResume = state.canResume, redelivers = await redeliveryPrepared(session, state, continuesRestoredWork)
        guard permitsFreshStart || canResume || redelivers else {
            throw NativeControlError("Die ursprüngliche Claude-Konversation fehlt; kein frischer Ersatzstart.")
        }
        // Phone instructions may only reopen the saved conversation, never silently start fresh.
        guard continuesRestoredWork || canResume else { return .skipped }
        let configuration = try await restoredClaudeConfiguration(session, sessionID: sessionID, canResume: canResume)
        try await authorize()
        let restored = session.restoredClaudeSession(
            conversation: session.threadID == nil ? sessionID.uuidString.lowercased() : nil,
            at: state.lastActivityAt ?? session.updatedAt,
        )
        try await startRestoredClaudeRuntime(
            restored, runtime: runtime, configuration: configuration, stillWanted: stillWanted,
            replacementReceipt: replacementReceipt, authorize: authorize,
        )
        try await authorize()
        guard runtimeStore.runtime(for: session.id) === runtime else { throw SessionInputNotWanted() }
        await handleRestorationOutcome(.restored(restored), for: session, focusAfterRestore: focusAfterRestore)
        try await authorize()
        if continuesRestoredWork {
            await continueRestoredClaudeWork(restored, sessionID: sessionID, runtime: runtime, state: state)
            try await authorize()
        }
        return .restored(restored)
    }

    private func claudeResumeState(_ session: WorkspaceSession, sessionID: UUID) async -> ClaudeResumeState {
        await CockpitRemoteWorkers.refreshMirror(session.id)
        return await ClaudeResumeState.read(
            sessionID: sessionID, directory: URL(fileURLWithPath: session.path),
            configurationDirectory: ClaudeAccountsController.shared.configurationDirectory(for: session.accountID),
        )
    }

    func requireClaudeRestoreWork(
        _ session: WorkspaceSession, permit: CockpitGlobalStopPermit,
        stillWanted: (@MainActor (WorkspaceSession) -> Bool)?,
    ) throws {
        try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
        try CockpitResourceComposition.shared.requireMaterialization(session.id)
        try CockpitScopeStopLatch.shared.requireAllowed(session: session.id, project: session.projectID)
        try CockpitAccountWorkReserve.shared.requireWork(session.accountID)
        guard !Task.isCancelled, stillWanted?(session) ?? true else { throw CancellationError() }
    }

    private func continueRestoredClaudeWork(
        _ restored: WorkspaceSession, sessionID: UUID, runtime: WorkspaceSessionRuntime, state: ClaudeResumeState,
    ) async {
        await resumeClaudeSupervision(restored)
        CockpitClaudeWatchdog.restoredAt[sessionID] = Date()
        // Only a session recorded at work when it stopped goes on, and only if its transcript
        // agrees; an open goal goes on once per interruption; any other restore leaves it as it was.
        let claimed = CockpitTurnContinuation.claim(restored.id, covered: CockpitTurnContinuation.atLaunchCoversAll)
        continueInterruptedClaudeWork(
            restored, goal: state.interruptedGoal, reattached: runtime.lifecycle.didReattach,
            turnClaimed: claimed, wasWorking: state.wasWorking,
        )
    }
}

extension WorkspaceSession {
    func restoredClaudeSession(conversation: String? = nil, at date: Date = Date()) -> WorkspaceSession {
        WorkspaceSession(
            id: id, threadID: conversation ?? threadID, projectID: projectID, accountID: accountID,
            historyAccountID: historyAccountID, project: project,
            // Tiles handed over before bare "Codex" counted as generated get their Claude title here.
            session: Self.claudeTitle(session, model: model), account: account, model: model,
            reasoning: reasoning, permissions: permissions,
            memory: memory, computerUsePolicy: computerUsePolicy, path: path, activity: .starting,
            instructions: instructions,
            transcript: [.init(text: "$ claude --resume \(threadID ?? "")", tone: .accent)],
            updatedAt: date, lastActivityAt: date, restoration: .none, handoffOrigin: handoffOrigin,
            provider: .claude,
        )
    }
}
