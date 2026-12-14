import CodexAPI
import CoreDomain
import Foundation
import PersistenceAPI
import SessionFeature

extension CockpitRootView {
    var sessionCommandDialogs: SessionCommandDialogsModifier {
        SessionCommandDialogsModifier(
            pendingOpen: $pendingSessionOpen,
            pendingRename: $pendingSessionRename,
            pendingArchive: $pendingSessionArchive,
            pendingHandoff: $pendingSessionHandoff,
            openInNewTile: { request in
                pendingSessionOpen = nil
                executeOpen(request, placement: .newTile)
            },
            interruptCurrentAndOpen: { request in
                pendingSessionOpen = nil
                executeOpen(
                    request,
                    placement: .currentTile,
                    interruptCurrent: true,
                    interruptSelected: request.conflict == .bothProcessesRunning,
                )
            },
            interruptSelectedAndOpen: { request in
                pendingSessionOpen = nil
                let placement: PendingSessionOpen.Placement = request.conflict == .bothProcessesRunning
                    ? .newTile
                    : request.placement
                executeOpen(request, placement: placement, interruptSelected: true)
            },
            rename: renameSession,
            archive: archiveSession,
            manageAccounts: showAccountManagementFromHandoff,
            loadModels: loadRuntimeModels,
            loadHandoffPreview: prepareRuntimeSwitchPreview,
            handoff: executeRuntimeSwitch,
        )
    }

    func sessionActions(for session: WorkspaceSession) -> ProjectSessionActions {
        ProjectSessionActions(
            openHere: { requestOpen($0, from: session, placement: .currentTile) },
            openInNewTile: { requestOpen($0, from: session, placement: .newTile) },
            // A chat's or its helper's "new session" is another chat with a folder of its own.
            create: { isChatSession(session.id) ? newChat() : requestNewSession(in: session) },
            createInProject: { requestNewSession(in: session, project: $0) },
            authenticate: { openAuthenticationRecovery(for: session) },
            systemCheck: { openSystemCheckRecovery(for: session) },
            changeAccount: { requestAccountHandoff(for: session) },
            changePermissions: { requestPermissionSwitch(for: session) },
            changeMemory: { requestMemorySwitch(for: session) },
            isDictating: isDictating(in: session),
            canDictate: canDictate(in: session),
            dictate: { requestVoiceInput(for: session) },
            repairWorkingDirectory: { repairWorkingDirectory(for: session) },
            retryLocalProcess: { retryStoppedSession(for: session) },
            refreshCatalog: { Task { await refreshSessionCatalog() } },
            reconnect: reconnectSessionCatalog,
            closeTile: { closeTile(for: session) },
            stop: { stopSession(session) },
            fork: { forkSession($0, from: session) },
            handoff: { requestHandoff($0, from: session) },
            rename: { pendingSessionRename = PendingSessionRename(reference: $0) },
            archive: { requestArchive($0) },
            unarchive: { restoreArchivedSession($0) },
            unarchiveAndOpen: { unarchiveAndOpen($0, from: session) },
            summarize: { summarySession = session },
            minimize: { minimizeSessionTile(session) },
            refreshTerminal: { refreshTerminalSurface(for: session) },
            scheduleAction: automation == nil ? nil : { requestScheduledAction(for: session) },
            reviewChanges: { requestGitReview(for: session) },
            keyboardDiagnostics: runtimeStore.runtime(for: session.id)?.keyboardDiagnostics,
            goalControl: sessionGoalControl(for: session),
            unarchiveState: { unarchiveState(for: $0) },
        )
    }

    private func unarchiveAndOpen(_ request: ProjectSessionUnarchiveAndOpenRequest, from session: WorkspaceSession) {
        restoreArchivedSession(request.reference) { confirmed in
            request.dismissAfterConfirmation()
            Task { @MainActor in
                await Task.yield()
                requestOpen(confirmed, from: session, placement: .currentTile)
            }
        }
    }
}

extension CockpitRootView {
    func requestOpen(
        _ reference: ProjectSessionReference,
        from current: WorkspaceSession,
        placement: PendingSessionOpen.Placement,
    ) {
        if let existingID = runtimeStore.sessionID(boundTo: reference.id),
           let existing = workspaceSessions.first(where: { $0.id == existingID }) {
            let previousTiles = workspaceTiles
            Task {
                if placement == .currentTile, existing.id != current.id {
                    workspaceTiles.show(existing, replacing: current)
                } else {
                    workspaceTiles.reopen(existing)
                }
                guard await persistSessionsAndTiles() else {
                    workspaceTiles = previousTiles
                    showSessionError(SessionCommandUIError.persistenceUnavailable)
                    return
                }
                focus(existing)
            }
            return
        }
        if let conflict = openConflict(reference, current: current, placement: placement) {
            pendingSessionOpen = PendingSessionOpen(
                current: current,
                reference: reference,
                placement: placement,
                conflict: conflict,
            )
            return
        }
        let request = PendingSessionOpen(
            current: current,
            reference: reference,
            placement: placement,
            conflict: .currentProcessRunning,
        )
        executeOpen(request, placement: placement)
    }

    func openConflict(
        _ reference: ProjectSessionReference,
        current: WorkspaceSession,
        placement: PendingSessionOpen.Placement,
    ) -> PendingSessionOpen.Conflict? {
        let currentIsRunning = placement == .currentTile
            && runtimeStore.runtime(for: current.id)?.lifecycle.isRunning == true
        return switch (reference.status.isActivelyRunning, currentIsRunning) {
        case (true, true): .bothProcessesRunning
        case (true, false): .selectedThreadActive
        case (false, true): .currentProcessRunning
        case (false, false): nil
        }
    }

    func executeOpen(
        _ request: PendingSessionOpen,
        placement: PendingSessionOpen.Placement,
        interruptCurrent: Bool = false,
        interruptSelected: Bool = false,
        reviewedPermissions: SessionPermissionConfiguration? = nil,
        skipsStartPreflight: Bool = false,
    ) {
        if presentImportedOpenReview(
            request,
            placement: placement,
            interruptCurrent: interruptCurrent,
            interruptSelected: interruptSelected,
            reviewedPermissions: reviewedPermissions,
        ) {
            return
        }
        if requestOpenPreflight(
            request,
            placement: placement,
            interruptCurrent: interruptCurrent,
            interruptSelected: interruptSelected,
            reviewedPermissions: reviewedPermissions,
            skipsStartPreflight: skipsStartPreflight,
        ) {
            return
        }
        Task {
            do {
                guard let sessionCommands else { throw SessionCommandError.accountUnavailable }
                if interruptSelected {
                    _ = try await sessionCommands.interruptActiveTurn(request.reference)
                }
                if interruptCurrent, runtimeStore.runtime(for: request.current.id)?.lifecycle.isRunning == true {
                    _ = try await interruptRunningTurn(request.current, fallsBackOnNativeError: true)
                    try? await Task.sleep(for: .milliseconds(200))
                }
                let launch = try await sessionCommands.open(
                    request.reference, permissions: reviewedPermissions,
                )
                try await place(launch, from: request.current, placement: placement)
                await refreshSessionCatalog()
            } catch {
                showSessionError(error)
            }
        }
    }

    private func presentImportedOpenReview(
        _ request: PendingSessionOpen,
        placement: PendingSessionOpen.Placement,
        interruptCurrent: Bool,
        interruptSelected: Bool,
        reviewedPermissions: SessionPermissionConfiguration?,
    ) -> Bool {
        guard reviewedPermissions == nil,
              accountController.accounts.contains(where: {
                  $0.id == request.reference.account.id && $0.homeKind == .existingLocal
              })
        else { return false }
        pendingImportedSessionOpen = PendingImportedSessionOpen(
            request: request,
            placement: placement,
            interruptCurrent: interruptCurrent,
            interruptSelected: interruptSelected,
        )
        return true
    }

    private func requestOpenPreflight(
        _ request: PendingSessionOpen,
        placement: PendingSessionOpen.Placement,
        interruptCurrent: Bool,
        interruptSelected: Bool,
        reviewedPermissions: SessionPermissionConfiguration?,
        skipsStartPreflight: Bool,
    ) -> Bool {
        guard !skipsStartPreflight else { return false }
        pendingStartPreflightOpen = PendingStartPreflightOpen(
            request: request,
            placement: placement,
            interruptCurrent: interruptCurrent,
            interruptSelected: interruptSelected,
            reviewedPermissions: reviewedPermissions,
        )
        return true
    }

    func forkSession(_ reference: ProjectSessionReference, from current: WorkspaceSession) {
        guard !reference.status.isActivelyRunning else {
            showSessionErrorMessage(String(
                localized: "Ein aktiver Turn muss vor dem Fork beendet oder unterbrochen werden.",
                bundle: .main,
            ))
            return
        }
        Task {
            do {
                guard let sessionCommands else { throw SessionCommandError.accountUnavailable }
                let launch = try await sessionCommands.fork(reference)
                try await place(launch, from: current, placement: .newTile)
                await refreshSessionCatalog()
            } catch {
                showSessionError(error)
            }
        }
    }
}
