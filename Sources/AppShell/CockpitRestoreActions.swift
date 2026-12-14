import CoreDomain
import Foundation
import PersistenceAPI
import SessionFeature
import SwiftUI

extension CockpitRootView {
    var recoveryDecisionBinding: Binding<Bool> {
        Binding(
            get: { recoveryDecisionGate.requiresDecision && isPrimaryWindow },
            set: { _ in },
        )
    }

    func bootstrapWorkspace() async {
        await prepareBootstrap()
        let startedAt = ContinuousClock.now
        let restored = await persistenceController.restore(
            initialMode: sidebarMode, windowID: currentWindowID,
        )
        applyRestoredLayout(restored)
        await projectController.load()
        await registerChats()
        guard let build = await buildRestoredWorkspace(restored) else { return }
        guard let tileMigrationFailed = await persistSanitizedTilesIfNeeded(
            restored: restored,
            build: build,
        ) else { return }
        runtimeStore.bootstrap(workspaceSessions)
        guard await restoreHistoryBindings() else { return }
        await recoverInterruptedRuntimeSwitches()
        recentWorkspace.seedInitialBaseline(sessions: workspaceSessions)
        pendingRestoredFocusID = restored.layout.focusedSessionID
        didBootstrapWorkspace = true
        pruneMissingScopeStops()
        await retireStaleBootState()
        await persistenceController.recordWorkspaceUsable(
            duration: startedAt.duration(to: .now),
            sessionCount: build.sessions.count,
        )
        // Before the loops and the resume: the services an earlier run left in our own account homes
        // are ended once. The tile pruning stays in the background as before.
        await OpenCodeStartupOrder.sweep(isPrimaryWindow: isPrimaryWindow) {
            await OpenCodeSessionSupport.reapOrphanedServices()
        }
        pruneOrphanedOpenCodeTiles()
        presentWorkspaceRecoveryNotices(build: build.build)
        presentTileMigrationFailureIfNeeded(tileMigrationFailed)
        restoreLastFocusedSessionIfAllowed()
        loadSessionCatalogInBackground()
        startWorkspaceLoops()
        Task { await resumePreviouslyRunningSessions() }
    }

    private func prepareBootstrap() async {
        if isPrimaryWindow {
            CockpitAccountWorkReserve.shared.usageSettled = false
        }
        // Before restore and migrations: `launch-hold --status` must not show the previous run's
        // `released` while this launch is already held (the control slot publishes only later).
        await publishLaunchHoldStatus()
        SessionSpeedStore.clearSavedFastOnce()
        // Only a hash the keychain reports missing is created, beside the boot: nothing here waits for it.
        if ExternalAgentControlSetting.isOn {
            Task { await ExternalControlToken.ensureWhenMissing() }
        }
        OpenCodeFreeModels.shared.start()
        CockpitModelRegistry.shared.start { force in await refreshModelRegistry(force: force) }
        CockpitLeadRegisterModel.liveAccounts = { registryAccounts() }
    }

    /// Retires what an older run left behind: defaults no live session needs and the legacy OpenCode
    /// account. Both only run after the restored workspace was proven.
    private func retireStaleBootState() async {
        await pruneRetiredDefaultsEntries()
        retireLegacyOpenCodeAccount()
    }

    /// The entry earlier builds injected leaves the OpenCode list once the restored workspace shows
    /// that nothing names it: no tile, orchestrator, fallback group or policy (ADR 0039, Nachtrag
    /// 3.11.2026). Then the login state of the remaining accounts is read in the background.
    private func retireLegacyOpenCodeAccount() {
        guard isPrimaryWindow else { return }
        let policy = CockpitAccountExhaustionFallbackPolicy.self
        OpenCodeAccountsController.shared.retireLegacyAccount(inUse: OpenCodeWorkTargets.references(
            sessions: workspaceSessions.map(\.accountID),
            orchestrator: orchestration?.state.settings.orchestratorAccountID,
            groups: CockpitAccountFallbackGroups.load(),
            policies: [policy.key, policy.globalKey, policy.triggeredKey].map { policy.load(key: $0) },
        ))
        Task { await OpenCodeWorkTargets.shared.refresh() }
    }

    /// Removes services and config homes of tiles that no longer exist after a crash or a closed tile
    /// (review 8, point 5); a running tile's service stays. Runs in the background, because every tile
    /// is probed once through the CLI; the orphan sweep of the account homes runs before, awaited.
    private func pruneOrphanedOpenCodeTiles() {
        guard isPrimaryWindow else { return }
        Task {
            let isLive: @MainActor @Sendable (SessionID) -> Bool = { id in
                allWorkspaceSessions.contains { $0.id == id }
                    || CockpitResourceComposition.shared.sleeps[id] != nil
            }
            await OpenCodeSessionSupport.pruneOrphanedTiles(isLive: isLive)
            await OpenCodeSessionSupport.pruneUnconfiguredAccountTiles(isLive: isLive)
        }
    }

    private func startWorkspaceLoops() {
        guard isPrimaryWindow else { return }
        Task { await runAccountFailoverLoop() }
        Task { await runQuestionLoop() }
        // The loops run under the launch hold too; its sheet names what they leave waiting.
        countHeldLaunchWork()
    }

    /// Startup maintenance for historical restart locks of sessions that no longer exist.
    /// Only the primary window owns the shared latch; runtime memory counts as existing.
    func pruneMissingScopeStops() {
        guard isPrimaryWindow else { return }
        let keep = liveSessionIDs
        guard !keep.isEmpty else { return }
        _ = CockpitScopeStopLatch.shared.pruneMissingSessions(keeping: keep)
    }
}

extension CockpitRootView {
    func presentTileMigrationFailureIfNeeded(_ tileMigrationFailed: Bool) {
        guard let notice = WorkspaceTileMigrationNoticePolicy.notice(
            tileMigrationFailed: tileMigrationFailed,
            existingNotice: projectNotice,
        ) else { return }
        projectNotice = notice
    }

    func presentWorkspaceRecoveryNotices(build: WorkspaceRestoreBuildResult) {
        if build.rejectedReferenceCount > 0 {
            projectNotice = ProjectNotice(
                title: String(localized: "Einige Sessions konnten nicht zugeordnet werden", bundle: .main),
                message: String(
                    localized: """
                    Beschädigte oder doppelte Referenzen wurden isoliert; \
                    die übrigen Kacheln sind verfügbar.
                    """,
                    bundle: .main,
                ),
            )
        }
        if let failure = persistenceController.restoreFailure {
            projectNotice = ProjectNotice(
                title: String(localized: "Workspace konnte nicht geladen werden", bundle: .main),
                message: String(
                    localized: "\(failure.message) Nächster Schritt: \(failure.nextAction)",
                    bundle: .main,
                ),
            )
        }
        if let startupIssue {
            projectNotice = ProjectNotice(
                title: startupIssue.title,
                message: startupIssue.noticeMessage,
            )
        }
    }

    /// Stopped, migrating, unreviewed imported or already reopening tiles are not restored here.
    private func restoreAdmissible(
        _ session: WorkspaceSession, reviewed: Bool, continuesRestoredWork: Bool,
    ) -> Bool {
        CockpitRuntimeSwitchTransactions.permitsRestore(session.id)
            && !scopeStopped(session) && !CockpitClaudeMigration.inFlight.contains(session.id)
            && (!requiresImportedSessionReview(session) || reviewed)
            && (!continuesRestoredWork || CockpitSessionReopenControl.openingTargets[session.id] == nil)
    }

    /// `resumes`: a stopped tile resumes its thread again, even when this run restored it before.
    func restore(
        _ session: WorkspaceSession, focusAfterRestore: Bool,
        reviewedPermissions: SessionPermissionConfiguration? = nil,
        resumes: Bool = false, recordsManualOpen: Bool = true,
        stillWanted: (@MainActor (WorkspaceSession) -> Bool)? = nil,
        continuesRestoredWork: Bool = true,
        replacementReceipt: WorkspaceSessionReplacementReceipt? = nil, existingRetainedOnly: Bool = false,
        authorizeLaunch: (@MainActor @Sendable () async throws -> Void)? = nil,
        beforeSupervision: (@MainActor (WorkspaceSession) async -> Bool)? = nil,
    ) async {
        guard await permitsResourceRestore(
            session, reviewedPermissions: reviewedPermissions, manual: recordsManualOpen && focusAfterRestore,
        ) else { return }
        let manual = recordsManualOpen && focusAfterRestore
        CockpitResourceComposition.shared.manualStarts.formUnion(manual ? [session.id] : [])
        defer { CockpitResourceComposition.shared.manualStarts.subtract(manual ? [session.id] : []) }
        guard stillWanted?(session) ?? true, let permit = CockpitGlobalStopPolicy.shared.workPermit() else { return }
        guard restoreAdmissible(
            session, reviewed: reviewedPermissions != nil, continuesRestoredWork: continuesRestoredWork,
        ) else { return }
        guard CockpitRestoreInFlight.begin(session.id, retainedOnly: existingRetainedOnly) else {
            if stillWanted != nil {
                await CockpitRestoreInFlight.wait(for: session.id)
            }
            return
        }
        defer { CockpitRestoreInFlight.finish(session.id) }
        guard await restorePassesSavingMode(session, focusAfterRestore: focusAfterRestore) else { return }
        guard claimRestoreWindow(session, focusAfterRestore: focusAfterRestore) else { return }
        if session.isClaudeSession || session.isOpenCodeSession || session.isAntigravitySession {
            return await restoreOwnConversationSession(
                session, focusAfterRestore: focusAfterRestore, stillWanted: stillWanted,
                continuesRestoredWork: continuesRestoredWork, replacementReceipt: replacementReceipt,
                existingRetainedOnly: existingRetainedOnly,
            )
        }
        await protectSessionAtWorkReserve(session)
        let outcome = await guardedCodexRestore(
            session, reviewedPermissions: reviewedPermissions, resumes: resumes,
            stillWanted: stillWanted, permit: permit, replacementReceipt: replacementReceipt,
            existingRetainedOnly: existingRetainedOnly, authorizeLaunch: authorizeLaunch,
            defersManagedContextRegistration: beforeSupervision != nil,
        )
        guard CockpitGlobalStopPolicy.shared.isCurrent(permit), stillWanted?(session) ?? true,
              await completeRestoreBeforeSupervision(
                  outcome, beforeSupervision: beforeSupervision, stillWanted: stillWanted, permit: permit,
              ) else { return }
        await handleRestorationOutcome(
            outcome, for: session, focusAfterRestore: focusAfterRestore, recordsManualOpen: recordsManualOpen,
        )
    }

    func loadSessionCatalogInBackground() {
        let sessions = workspaceSessions
        let references = persistenceController.sessionReferences
        let controller = sessionCatalogController
        Task {
            await controller.load(
                for: sessions,
                projectPaths: projectController.projects.map(\.canonicalPath),
                persistedReferences: references,
            )
            await refreshWorkspaceSessionTitles()
        }
    }

    func restoreLastFocusedSessionIfAllowed() {
        guard didBootstrapWorkspace,
              restorePolicy == .automatic,
              let id = pendingRestoredFocusID,
              let session = workspaceSessions.first(where: { $0.id == id })
        else { return }
        pendingRestoredFocusID = nil
        guard !requiresImportedSessionReview(session) else { return }
        focus(session, recordsManualOpen: false)
    }

    func replaceWorkspaceSession(_ session: WorkspaceSession) {
        windowRegistry.unarchive([session.id])
        guard let index = workspaceSessions.firstIndex(where: { $0.id == session.id }) else { return }
        CockpitTilePredecessors.note(workspaceSessions[index], replacedBy: session)
        workspaceSessions[index] = session
    }

    @discardableResult
    func persistSessionsAndTiles() async -> Bool {
        do {
            return try await SessionProjectMoveWorkspaceMutation.shared.withMutation {
                // The save replaces every session row and tile: archived sessions must be part of it.
                let sessions = allWorkspaceSessions
                guard await persistenceController.persist(
                    sessions: sessions,
                    tiles: workspaceTiles.persisted(using: sessions),
                ) else { return false }
                try await sessionCommands?.setHistoryBindings(persistenceController.sessionReferences)
                return true
            }
        } catch { return false }
    }
}
