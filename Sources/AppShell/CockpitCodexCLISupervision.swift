import CoreDomain
import Foundation
import OrchestrationFeature
import ProjectFeature

extension CockpitRootView {
    func superviseCodexCLI(_ session: WorkspaceSession) async {
        guard CockpitPersistentTerminals.permitsAutomaticSupervision(
            for: session, process: runtimeStore.runtime(for: session.id)?.lifecycle.existingProcessIdentity,
        ) else { return }
        guard let controller = orchestration, let commands = sessionCommands, let threadID = session.threadID else {
            return
        }
        guard let runtimeIdentifier = codexCLIIdentifier(session.id) else { return }
        let context = automaticAssignmentContext(session, runtimeIdentifier: runtimeIdentifier, terminal: true)
        let root = self
        await CodexCLIOrchestrationWorkers.shared
            .attach(context, commands: commands) { identity, text, user, authorize in
                try await root.sendToSupervisedCLI(text, identity: identity, userReply: user, authorize: authorize)
            }
        await registerManagedContext(
            context, session: session, threadID: threadID, selecting: true, controller: controller,
        )
    }

    func automaticAssignmentContext(
        _ session: WorkspaceSession, runtimeIdentifier: String = "unconnected", terminal: Bool = false,
    ) -> OrchestrationSessionContext {
        .init(
            identity: .init(
                accountID: session.accountID, projectID: session.projectID, sessionID: session.id,
                threadID: session.threadID, runtimeIdentifier: runtimeIdentifier,
            ),
            title: session.session, workingDirectory: URL(fileURLWithPath: session.path),
            model: .init(
                model: session.model, reasoningEffort: session.reasoning,
                provider: session.isClaudeSession ? .claudeCode : .codex,
            ), permissions: session.permissions,
            usesTerminalInput: terminal,
        )
    }

    /// Only present sessions (visible tile, running process, restore or reopen in flight) are
    /// supervised. Passing every workspace session kept all closed tiles supervised: on 12.11.2026
    /// 2564 selections (1629 sessions, 2508 of closed tiles, 935 doubled as `unconnected`) were 782 KB
    /// of each 2.9 MB orchestration save, and every closed tile was offered for assignment each minute.
    /// Before the workspace bootstrap no tile is restored yet, so every session still counts.
    func assignWorkspaceSessions() async {
        guard isPrimaryWindow, let orchestration else { return }
        let present = didBootstrapWorkspace ? presentSessionIDs() : Set(workspaceSessions.map(\.id))
        let contexts = workspaceSessions.filter { present.contains($0.id) }.map { automaticAssignmentContext($0) }
        let before = orchestration.state
        let offered = CockpitSessionAssignmentGate.contexts(contexts, state: before)
        await orchestration.assignSessions(offered)
        CockpitSessionAssignmentGate.record(
            contexts, offered: offered, state: before, unchanged: orchestration.state == before,
        )
        await reconcileOrphanedTasks()
        await orchestration.releaseAbsentSessions(present: present)
    }

    func persistAndSuperviseRestoredSession(_ session: WorkspaceSession) async {
        await persistSessionsAndTiles()
        // Reattach status inside this session's restore fence, before the next serial
        // maintenance pass. Other retained sessions restore in their own existing tasks.
        guard !session.isClaudeSession else { return }
        if CockpitPersistentTerminals.hasSessionServer(for: session) {
            do { try await superviseRetainedCodexSession(session) }
            catch { orchestration?.reportConnectionError(error) }
        } else {
            let frontendNeedsManagedBackend = CockpitPersistentTerminals.needsManagedBackendReattachment(
                for: session, process: runtimeStore.runtime(for: session.id)?.lifecycle.existingProcessIdentity,
            )
            if frontendNeedsManagedBackend {
                if await reattachRetainedCodexBackend(session) {
                    do { try await superviseRetainedCodexSession(session) }
                    catch { orchestration?.reportConnectionError(error) }
                }
                return
            }
            await superviseCodexCLI(session)
        }
    }

    /// Cold app restart has no in-memory server binding. Discover only the exact persistent
    /// backend; a missing, racing or unknown receipt must not create a new backend or CLI worker.
    func reattachRetainedCodexBackend(_ session: WorkspaceSession) async -> Bool {
        guard let connector = orchestrationConnector, let threadID = session.threadID,
              let controller = orchestration, let runtime = runtimeStore.runtime(for: session.id),
              runtime.lifecycle.isRunning,
              let process = runtime.lifecycle.existingProcessIdentity,
              CockpitPersistentTerminals.needsManagedBackendReattachment(for: session, process: process)
        else { return false }
        let binding = RuntimeSwitchSourceBinding(session)
        let historyAccountID = session.effectiveHistoryAccountID
        do {
            guard let connection = try await connector.existingTerminalConnection(
                accountID: session.accountID, sessionID: session.id,
                historyAccountID: historyAccountID,
            ), connection.preservesSessionOnDetach else { return false }
            guard !Task.isCancelled, orchestration === controller,
                  workspaceSessions.contains(where: { candidate in
                      candidate.id == session.id && RuntimeSwitchSourceBinding(candidate) == binding
                          && candidate.effectiveHistoryAccountID == historyAccountID
                  }), runtimeStore.runtime(for: session.id) === runtime,
                  runtime.lifecycle.isRunning,
                  runtime.lifecycle.existingProcessIdentity == process else { return false }
            CockpitPersistentTerminals.noteConnection(connection, for: session)
            return session.threadID == threadID
        } catch {
            return false
        }
    }

    func superviseRetainedCodexSession(_ session: WorkspaceSession) async throws {
        guard CockpitPersistentTerminals.permitsAutomaticSupervision(
            for: session, process: runtimeStore.runtime(for: session.id)?.lifecycle.existingProcessIdentity,
        ) else { throw OrchestrationError.unavailable }
        guard let connector = orchestrationConnector, let commands = sessionCommands,
              let controller = orchestration, let threadID = session.threadID,
              let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.isRunning,
              let process = runtime.lifecycle.existingProcessIdentity else {
            throw OrchestrationError.unavailable
        }
        let binding = RuntimeSwitchSourceBinding(session)
        let current: @MainActor @Sendable () -> Bool = {
            !Task.isCancelled && !CockpitRunningSessionMemory.isTerminating
                && orchestration === controller
                && permitsLeadSupervision(session)
                && workspaceSessions.contains { $0.projectID == session.projectID
                    && RuntimeSwitchSourceBinding($0) == binding
                }
                && runtimeStore.runtime(for: session.id) === runtime
                && runtime.accountID == session.accountID && runtime.threadID == threadID
                && runtime.lifecycle.isRunning && runtime.lifecycle.existingProcessIdentity == process
        }
        guard current() else { throw OrchestrationError.stale }
        let connection = try await supervisionConnection(for: session, connector: connector)
        guard current() else { throw OrchestrationError.stale }
        let context = try await orchestrationContext(
            for: session, threadID: threadID, runtimeIdentifier: connection.runtimeIdentifier,
            permissions: session.permissions, connector: connector, commands: commands,
            authorize: { guard current() else { throw OrchestrationError.stale } },
            existingRetainedOnly: isProjectLeadTile(session.id),
        )
        guard current() else { throw OrchestrationError.stale }
        await registerManagedContext(
            context,
            session: session,
            threadID: threadID,
            selecting: true,
            controller: controller,
            stillCurrent: current,
        )
        await controller.refreshLiveStatus(for: context, stillCurrent: current)
    }

    private func permitsLeadSupervision(_ session: WorkspaceSession) -> Bool {
        !isProjectLeadTile(session.id) || (!scopeStopped(session)
            && !CockpitManualGoalPauses.holds(session)
            && CockpitAccountWorkReserve.shared.blocked[session.accountID] == nil)
    }

    private func supervisionConnection(
        for session: WorkspaceSession, connector: any OrchestrationSessionConnecting,
    ) async throws -> OrchestrationTerminalConnection {
        if isProjectLeadTile(session.id) {
            guard let existing = try await connector.existingTerminalConnection(
                accountID: session.accountID, sessionID: session.id,
                historyAccountID: session.effectiveHistoryAccountID,
            ) else { throw OrchestrationError.unavailable }
            return existing
        }
        return try await connector.terminalConnection(
            accountID: session.accountID, sessionID: session.id, historyAccountID: session.effectiveHistoryAccountID,
        )
    }

    private func sendToSupervisedCLI(
        _ text: String, identity: OrchestrationSessionIdentity, userReply: Bool,
        authorize: @escaping @Sendable () async throws -> Void,
    ) async throws {
        let check: @MainActor () async throws -> Void = {
            guard let session = workspaceSessions.first(where: { $0.id == identity.sessionID }),
                  session.accountID == identity.accountID, session.threadID == identity.threadID,
                  codexCLIIdentifier(session.id) == identity.runtimeIdentifier,
                  let context = orchestration?.currentContext(forSession: session.id), context.identity == identity,
                  context.permissions == session.permissions,
                  context.workingDirectory == URL(fileURLWithPath: session.path),
                  context.model?.model == session.model, context.model?.reasoningEffort == session.reasoning,
                  let sessionCommands, let threadID = identity.threadID else {
                throw SessionInputNotWanted()
            }
            let observation = try await sessionCommands.observeCLI(accountID: identity.accountID, threadID: threadID)
            let answering = userReply && observation.waiting?.pending?.status == .waitingOnUserInput
            guard (!observation.isWorking && observation.waiting?.pending == nil) || answering else {
                throw SessionInputNotReady()
            }
            try await authorize()
        }
        let marked = userReply ? text : SessionInputSender.orchestrator.typed(text, claude: false)
        if try await deliverSupervisedCLIOverAppServer(
            marked, identity: identity, userReply: userReply, check: check,
        ) {
            return
        }
        try await typeAnswer(marked, into: identity.sessionID, conditions: .init(
            lockUntil: .distantPast, check: check, beforeInput: check,
        ))
    }

    private func deliverSupervisedCLIOverAppServer(
        _ marked: String, identity: OrchestrationSessionIdentity, userReply: Bool,
        check: @MainActor () async throws -> Void,
    ) async throws -> Bool {
        guard let session = workspaceSessions.first(where: { $0.id == identity.sessionID }) else { return false }
        let process = runtimeStore.runtime(for: session.id)?.lifecycle.existingProcessIdentity
        guard CockpitPersistentTerminals.hasSessionServer(for: session)
            || CockpitPersistentTerminals.needsManagedBackendReattachment(for: session, process: process) else {
            let reason = Self.noCodexBackendReason
            noteCodexTypedFallback(context: "codex-cli-supervision", session: session, reason: reason)
            return false
        }
        try await check()
        switch await deliverCodexTextOverAppServer(marked, to: session, asUser: userReply) {
        case .accepted:
            return true
        case .deferred:
            throw SessionInputNotReady()
        case let .unconfirmed(reason):
            throw NativeControlError(reason)
        case let .fallback(reason):
            noteCodexTypedFallback(context: "codex-cli-supervision", session: session, reason: reason)
            return false
        }
    }

    func codexCLIIdentifier(_ id: SessionID) -> String? {
        guard let pid = runtimeStore.runtime(for: id)?.lifecycle.processIdentifier,
              let start = ProcessAncestry.startDate(of: pid) else { return nil }
        return "codex-cli-\(id.rawValue)-\(pid)-\(start.timeIntervalSince1970)"
    }
}
