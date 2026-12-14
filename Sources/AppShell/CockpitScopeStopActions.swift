import AutomationDomain
import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI

extension CockpitRootView {
    /// Supplies the stopped-scope latch with each tile's project, so a stopped project also covers
    /// tiles that are restored or opened later.
    func configureScopeStop() {
        CockpitScopeStopLatch.shared.projectOf = { id in windowRegistry.hotSession(for: id)?.projectID }
        CockpitScopeStopCenter.shared.history = { session in
            let binding = SessionGoalBinding(session)
            guard let commands = sessionCommands, let thread = session.threadID,
                  windowRegistry.hotSession(for: binding.sessionID).map({ binding.matches($0) }) == true,
                  scopeStopped(session) else { return "" }
            let messages = try await commands.readVisibleHistory(
                accountID: session.accountID, threadID: thread,
                limits: .init(maximumMessages: 8, maximumCharacters: 8000),
            )
            guard windowRegistry.hotSession(for: binding.sessionID).map({ binding.matches($0) }) == true,
                  scopeStopped(session) else { return "" }
            return messages.map { "\($0.role.rawValue): \($0.text)" }.joined(separator: "\n\n")
        }
    }

    /// Asks first: what this stop covers, counted from what the Cockpit already holds.
    func requestScopeStop(_ scope: CockpitStopScope, title: String) {
        guard isPrimaryWindow else { return }
        var title = title
        if case let .session(id, _) = scope, let session = windowRegistry.hotSession(for: id) {
            title = SessionDisplayName.label(for: session, among: workspaceSessions)
        }
        let sessions = scopeStopSessions(scope)
        let workers = sessions.count { CockpitWorkerLinks.shared.links[$0] != nil }
        let processes = sessions.reduce(0) { $0 + (sessionBackgroundWork[$1]?.runningBackground ?? 0) }
        let schedules = automation?.scheduling.actions.count { action in
            action.nextRunAt != nil && scheduleTarget(action.target, isIn: scope, sessions: sessions)
        } ?? 0
        CockpitScopeStopCenter.shared.pending = .init(
            scope: scope, title: title, sessions: sessions.count - workers, workers: workers,
            processes: processes, schedules: schedules,
        )
    }

    /// The global stop's discovery and executor, limited to this scope; the global latch stays open.
    func performScopeStop(_ request: CockpitScopeStopCenter.Request) {
        Task {
            guard let report = await executeScopeStop(request.scope, origin: .user) else { return }
            CockpitScopeStopCenter.shared.outcome = .init(
                title: request.title, stopped: scopeStopSessions(request.scope).compactMap { id in
                    windowRegistry.hotSession(for: id)?.session
                }, paused: request.schedules, failed: report.failures.count,
                persistenceFailed: report.failures.contains { $0.stage == .persistence },
            )
        }
    }

    /// UI and direct control share latch, ownership discovery and confirmed termination.
    func executeScopeStop(
        _ scope: CockpitStopScope, origin: CockpitStopOrigin = .user,
    ) async -> CockpitGlobalStopReport? {
        let center = CockpitScopeStopCenter.shared
        guard isPrimaryWindow else { return nil }
        let ids = scopeStopSessions(scope)
        guard center.begin(scope, sessions: ids) else { return nil }
        defer { center.end(scope) }
        let sessions = workspaceSessions.filter { ids.contains($0.id) }
        let latch = CockpitScopeStopLatch.shared
        let controller = CockpitGlobalStopController(
            latch: CockpitScopeStopActivation(latch: latch, sessions: ids, project: scope.project, origin: origin),
            origin: origin,
            cancelPendingWork: {
                CockpitResourceComposition.shared.cancelStarts(in: ids, project: scope.project)
                CockpitTypingLock.cancelPending(for: ids)
                discardDeferredDelegations(sessions: ids, project: scope.project)
            },
            actionSources: [
                .init(id: "scope-queue") {
                    await rejectQueuedInstructions(sessions: ids, project: scope.project)
                    return []
                },
                .init(id: "workspace") { sessions.flatMap { globalStopActions(for: $0) } },
            ],
        )
        return await controller.stop()
    }

    /// An explicit session click restores that binding; a project release starts nothing.
    func resumeScope(_ scope: CockpitStopScope) {
        guard isPrimaryWindow, !CockpitScopeStopCenter.shared.isStopping(scope) else { return }
        if case let .session(id, _) = scope {
            guard let session = windowRegistry.hotSession(for: id) else { return }
            reopenStoppedSession(session)
            return
        }
        guard case let .project(project) = scope else { return }
        do {
            try CockpitScopeStopLatch.shared.releaseProject(project, retaining: scopeStopSessions(scope))
            projectNotice = .init(
                title: String(localized: "Sperre aufgehoben", bundle: .main),
                message: String(
                    localized: "Nichts läuft automatisch an. Sessions einzeln über „…“ › Prozess starten.",
                    bundle: .main,
                ),
            )
        } catch { showSessionError(error) }
    }

    /// Restores only the clicked original binding, without resuming/replacing its native Goal.
    func reopenStoppedSession(
        _ session: WorkspaceSession, reviewedPermissions: SessionPermissionConfiguration? = nil,
    ) {
        guard isPrimaryWindow, session.threadID != nil,
              !CockpitGlobalStopPolicy.shared.isStopped,
              !CockpitScopeStopLatch.shared.isStopped(project: session.projectID),
              !CockpitScopeStopCenter.shared.blocksRestore(session: session.id, project: session.projectID)
        else { return }
        if requiresImportedSessionReview(session), reviewedPermissions == nil {
            pendingImportedSessionRestore = session
            return
        }
        let binding = SessionGoalBinding(session)
        Task {
            do {
                try await CockpitTypingLock.tryRunForExplicitRestore(session.id, project: session.projectID) {
                    guard let current = windowRegistry.hotSession(for: binding.sessionID),
                          binding.matches(current),
                          !CockpitGlobalStopPolicy.shared.isStopped,
                          !CockpitScopeStopCenter.shared.blocksRestore(session: current.id, project: current.projectID)
                    else { return }
                    if try await resumeResourceStoppedSession(current, reviewedPermissions: reviewedPermissions) {
                        return
                    }
                    let pending = current.awaitingRestoration()
                    guard let runtime = runtimeStore.materialize(pending) else { return }
                    // Install the pending descriptor before release: a renderer cannot restart
                    // the former launch while the explicit native restore awaits its connection.
                    do { try CockpitScopeStopLatch.shared.releaseSession(current.id, project: current.projectID) }
                    catch { runtime.updateDescriptor(current); throw error }
                    replaceWorkspaceSession(pending)
                    await restore(
                        pending, focusAfterRestore: false, reviewedPermissions: reviewedPermissions, resumes: true,
                        stillWanted: { candidate in
                            binding.matches(candidate)
                                && windowRegistry.hotSession(for: binding.sessionID).map(binding.matches) == true
                                && !scopeStopped(candidate)
                                && !CockpitScopeStopCenter.shared.blocksRestore(
                                    session: candidate.id, project: candidate.projectID,
                                )
                        }, continuesRestoredWork: false,
                    )
                }
            } catch { showSessionError(error) }
        }
    }

    /// Await just this tile's presentation write; the original restore still owns the runtime.
    func openTileForSessionReopen(_ session: WorkspaceSession, requestID: String) async throws {
        guard CockpitSessionReopenControl.openingTargets[session.id] == requestID else {
            throw CancellationError()
        }
        if !workspaceTiles.isVisible(session.id) {
            let previous = workspaceTiles
            workspaceTiles.reopen(session)
            let opened = workspaceTiles.tiles.first { $0.sessionID == session.id }
            guard await persistSessionsAndTiles() else {
                if workspaceTiles.tiles.first(where: { $0.sessionID == session.id }) == opened {
                    _ = workspaceTiles.restoreTile(opened, from: previous)
                }
                throw SessionCommandUIError.persistenceUnavailable
            }
        }
        guard workspaceTiles.isVisible(session.id),
              CockpitSessionReopenControl.openingTargets[session.id] == requestID else {
            throw CancellationError()
        }
        CockpitClosedTiles.forget(session.id)
        CockpitWorkerReopenProtection.shared.rememberReopen(
            id: session.id, link: CockpitWorkerLinks.shared.links[session.id],
        )
    }

    func persistDirectoryRepair(_ repaired: WorkspaceSession, previous: WorkspaceSession) async throws {
        runtimeStore.runtime(for: repaired.id)?.updateDescriptor(repaired)
        replaceWorkspaceSession(repaired)
        guard await persistSessionsAndTiles() else {
            // Undo only our descriptor, preserving other bindings, edits and running targets.
            if let latest = windowRegistry.hotSession(for: repaired.id),
               CockpitSessionReopenControl.mayRollback(
                   repaired,
                   current: latest,
                   running: runtimeStore.runtime(for: repaired.id)?.lifecycle
                       .isRunning == true,
               ) {
                replaceWorkspaceSession(previous)
                runtimeStore.runtime(for: repaired.id)?.updateDescriptor(previous)
                _ = await persistSessionsAndTiles()
            }
            throw SessionCommandUIError.persistenceUnavailable
        }
        // The fallback adoption and the operator's repair both move the tile: its lead stays bound (TC#107).
        Self.recordWorkerRelocation(of: repaired.id, from: previous.path, to: repaired.path)
    }

    func confirmedDirectoryRepair(
        _ repaired: WorkspaceSession, runtime: WorkspaceSessionRuntime?, generation: UInt64?,
    ) throws -> WorkspaceSession {
        guard let latest = windowRegistry.hotSession(for: repaired.id),
              CockpitSessionReopenControl.sameBinding(repaired, latest),
              runtimeStore.runtime(for: repaired.id) === runtime,
              runtime?.lifecycle.userInputGeneration == generation else { throw NativeControlError("TARGET_CHANGED") }
        return latest
    }

    func scopeStopped(_ session: WorkspaceSession) -> Bool {
        CockpitScopeStopLatch.shared.blocks(session: session.id, project: session.projectID)
    }

    /// A worker never starts into a stopped project or for a stopped requester, before any worktree.
    func unstoppedWorkerAccount(
        _ action: OrchestratorAction, provider: WorkerProvider, parent: WorkspaceSession?, project: PersistedProject,
        explicit: AccountID?,
    ) throws -> AccountID {
        try CockpitScopeStopLatch.shared.requireAllowed(session: parent?.id, project: project.id)
        return try workerExecutionAccount(action, provider: provider, parent: parent, explicit: explicit)
    }

    func scopeStopSessions(_ scope: CockpitStopScope) -> Set<SessionID> {
        scope.sessions(
            open: workspaceTiles.visibleSessions(in: workspaceSessions).map { ($0.id, $0.projectID) },
            links: CockpitWorkerLinks.shared.links,
        )
    }

    private func scheduleTarget(
        _ target: ScheduledTarget, isIn scope: CockpitStopScope, sessions: Set<SessionID>,
    ) -> Bool {
        switch target {
        case let .session(session): sessions.contains(session.sessionID) || scope.project == session.projectID
        case let .project(project), let .orchestrator(project?): scope.project == project
        case .orchestrator(nil): false
        }
    }

    /// Waiting inputs for the scope end as rejected through the existing transition; none is replayed.
    private func rejectQueuedInstructions(sessions: Set<SessionID>, project: ProjectID?) async {
        let journal = NativeInstructionJournal.shared
        let waiting = journal.records.values.filter {
            $0.receipt.phase == .waiting
                && (sessions.contains($0.receipt.target.sessionID) || $0.receipt.target.projectID == project)
        }
        for record in waiting {
            _ = try? await journal.transition(
                record.receipt.intentID, to: .rejected, detail: "Bereich gestoppt; keine Zustellung.",
            )
        }
    }
}
