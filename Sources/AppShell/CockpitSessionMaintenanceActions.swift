import CodexAPI
import Foundation
import SessionFeature

extension CockpitRootView {
    func renameSession(_ request: PendingSessionRename, name: String) {
        pendingSessionRename = nil
        Task {
            do {
                guard let sessionCommands else { throw SessionCommandError.accountUnavailable }
                try await sessionCommands.rename(request.reference, to: name)
                renameWorkspaceSession(key: request.reference.id, name: name)
                await persistSessionsAndTiles()
                await refreshSessionCatalog()
            } catch {
                showSessionError(error)
            }
        }
    }

    func requestArchive(_ reference: ProjectSessionReference) {
        let boundID = runtimeStore.sessionID(boundTo: reference.id)
        let isRunning = boundID.flatMap { runtimeStore.runtime(for: $0)?.lifecycle.isRunning } ?? false
        pendingSessionArchive = PendingSessionArchive(
            reference: reference,
            stopsRunningTile: isRunning,
        )
    }

    func archiveSession(_ request: PendingSessionArchive) {
        pendingSessionArchive = nil
        Task {
            do {
                guard let sessionCommands else { throw SessionCommandError.accountUnavailable }
                let sessionID = runtimeStore.sessionID(boundTo: request.reference.id)
                if let sessionID {
                    try await runtimeStore.runtime(for: sessionID)?.lifecycle.stop()
                }
                try await sessionCommands.archive(request.reference)
                if let sessionID {
                    runtimeStore.remove(sessionID)
                    windowRegistry.removeSessions { $0.id == sessionID }
                    workspaceTiles.remove(sessionID: sessionID)
                    windowRegistry.release(sessionID, for: currentWindowID)
                }
                await persistSessionsAndTiles()
                await pruneRetiredDefaultsEntries()
                await refreshSessionCatalog()
            } catch {
                showSessionError(error)
            }
        }
    }

    func restoreArchivedSession(
        _ reference: ProjectSessionReference,
        openAfterConfirmation: ((ProjectSessionReference) -> Void)? = nil,
    ) {
        guard requirePrimaryWindow() else { return }
        let confirmationAction = openAfterConfirmation.map(ArchiveRecoveryOpenAction.init)
        archivedSessionRecoveryController.restore(
            reference,
            unarchive: { reference in
                guard let sessionCommands else { throw SessionCommandError.accountUnavailable }
                try await sessionCommands.unarchive(reference)
            },
            refresh: { account in
                await refreshSessionCatalog(account: account)
            },
            openAfterConfirmation: confirmationAction,
            presentNotice: { notice in
                projectNotice = notice
            },
        )
    }

    func refreshSessionCatalog() async {
        await sessionCatalogController.load(
            for: workspaceSessions,
            projectPaths: projectController.projects.map(\.canonicalPath),
            persistedReferences: persistenceController.sessionReferences,
            forceRefresh: true,
        )
        await refreshWorkspaceSessionTitles()
        await reconcileCatalogActivityDates()
    }

    func refreshSessionCatalog(
        account: CodexAccountDescriptor,
    ) async -> WorkspaceSessionAccountRefreshResult {
        let result = await sessionCatalogController.refreshAccount(
            account,
            for: workspaceSessions,
            projectPaths: projectController.projects.map(\.canonicalPath),
            persistedReferences: persistenceController.sessionReferences,
        )
        await refreshWorkspaceSessionTitles()
        await reconcileCatalogActivityDates()
        return result
    }

    /// An imported tile was stamped with the import time. For a closed Codex chat the catalog's
    /// native last activity is the truth; repairing it restores the same newest-first order the
    /// other apps show. A running tile keeps its live date until it ends.
    private func reconcileCatalogActivityDates() async {
        var changed = false
        for index in workspaceSessions.indices {
            let session = workspaceSessions[index]
            guard let reference = sessionCatalogController.reference(for: session),
                  reference.updatedAt.timeIntervalSince1970.isFinite,
                  reference.updatedAt < session.updatedAt,
                  runtimeStore.runtime(for: session.id)?.lifecycle.isRunning != true
            else { continue }
            let repaired = session.withActivity(at: reference.updatedAt)
            workspaceSessions[index] = repaired
            runtimeStore.runtime(for: session.id)?.updateDescriptor(repaired)
            changed = true
        }
        if changed {
            recentWorkspace.seedInitialBaseline(sessions: workspaceSessions)
            await persistSessionsAndTiles()
        }
    }

    func workingDirectory(for path: String) async throws -> URL {
        try await Task.detached(priority: .utility) {
            let url = URL(
                fileURLWithPath: (path as NSString).expandingTildeInPath,
                isDirectory: true,
            )
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(
                atPath: url.path,
                isDirectory: &isDirectory,
            ), isDirectory.boolValue else {
                throw SessionCommandUIError.workingDirectoryUnavailable
            }
            return url.standardizedFileURL.resolvingSymlinksInPath()
        }.value
    }

    func showSessionError(_ error: Error) {
        showSessionErrorMessage(error.localizedDescription)
    }

    func showSessionErrorMessage(_ message: String) {
        projectNotice = ProjectNotice(
            title: String(localized: "Sessionaktion fehlgeschlagen", bundle: .main),
            message: message,
        )
    }

    func renameWorkspaceSession(key: CodexThreadKey, name: String) {
        guard revivedSession(where: { $0.threadKey == key }) != nil,
              let index = workspaceSessions.firstIndex(where: { $0.threadKey == key }) else { return }
        let current = workspaceSessions[index]
        SessionDisplayName.rememberManualTitle(name, for: current.id)
        workspaceSessions[index] = current.renamed(to: name)
    }
}
