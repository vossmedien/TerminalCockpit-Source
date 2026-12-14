import CoreDomain
import Foundation
import PersistenceAPI
import SwiftUI

extension CockpitRootView {
    func performEmptyStateAction(_ action: WorkspaceEmptyStateAction) {
        guard requirePrimaryWindow() else { return }
        switch action {
        case .addProject:
            Task { projectNotice = await projectController.chooseAndAddFolder() }
        case .manageAccounts:
            showsAccounts = true
        case .newSession:
            requestContextualNewSession()
        case .showAllSessions:
            sessionActivityFilter = .all
        case .browseSessions:
            guard let project = contextualNewSessionProject else {
                projectNotice = ProjectNotice(
                    title: String(localized: "Projekt auswählen", bundle: .main),
                    message: String(
                        localized: "Wähle links das Projekt, dessen Codex-Threads du öffnen möchtest.",
                        bundle: .main,
                    ),
                )
                return
            }
            projectSessionBrowser = project
        }
    }

    var projectActions: ProjectSidebarActions {
        ProjectSidebarActions(
            edit: {
                guard requirePrimaryWindow() else { return }
                editedProject = $0
            },
            remove: {
                guard requirePrimaryWindow() else { return }
                pendingRemoval = $0
            },
            repair: { project in
                guard requirePrimaryWindow() else { return }
                Task { await projectController.repair(project) }
            },
            reveal: projectController.reveal,
            openInIDE: { project in
                Task {
                    if let path = await projectController.openInIDE(project, applicationPath: preferredIDEPath) {
                        preferredIDEPath = path
                    }
                }
            },
            chooseIDE: {
                Task {
                    if let path = await projectController.chooseIDE(currentPath: preferredIDEPath) {
                        preferredIDEPath = path
                    }
                }
            },
        )
    }

    func updateProject(
        _ project: PersistedProject,
        name: String,
        group: String?,
        order: Int,
        permissions: SessionPermissionConfiguration,
        newFolder: URL? = nil,
    ) {
        guard requirePrimaryWindow() else { return }
        Task {
            await projectController.update(
                project,
                name: name,
                group: group,
                order: order,
                defaultPermissions: permissions,
                newFolder: newFolder,
            )
        }
    }

    func chooseFolderForProjectUpdate() async -> URL? {
        guard let project = editedProject else { return nil }
        return await projectController.chooseFolderToRelocate(project)
    }

    func focus(_ session: WorkspaceSession) {
        focus(session, recordsManualOpen: true)
    }

    func focus(_ session: WorkspaceSession, recordsManualOpen: Bool, skipsStartPreflight: Bool = false) {
        let delays = delaysFocusForStartPreflight(
            session, recordsManualOpen: recordsManualOpen, skipsStartPreflight: skipsStartPreflight,
        )
        guard !delays else { return }
        guard !focusStoppedSession(session, recordsManualOpen: recordsManualOpen) else { return }
        guard !redirectResourceFocus(session, manual: recordsManualOpen) else { return }
        let requiresFreshLaunch = runtimeStore.requiresFreshLaunch(for: session.id)
        guard !requiresFreshLaunch || recordsManualOpen else { return }
        let session = requiresFreshLaunch && session.restoration == .none && session.threadID != nil
            ? session.awaitingRestoration() : session
        if requiresImportedSessionReview(session),
           runtimeStore.runtime(for: session.id)?.lifecycle.isRunning != true {
            pendingImportedSessionRestore = session
            return
        }
        switch session.restoration {
        case .pending:
            restoreFocusedSession(
                session,
                recordsManualOpen: recordsManualOpen,
                requiresFreshLaunch: requiresFreshLaunch,
            )
            return
        case let .failed(failure):
            openFailedSession(session, failure: failure, manualOpen: recordsManualOpen)
            return
        case .none:
            if session.threadID == nil,
               runtimeStore.runtime(for: session.id)?.lifecycle.isRunning != true {
                projectNotice = ProjectNotice(
                    title: String(localized: "Noch keine Session ausgewählt", bundle: .main),
                    message: String(
                        localized: "Öffne das Sessionmenü und wähle eine bestehende Session oder starte eine neue.",
                        bundle: .main,
                    ),
                )
                return
            }
        }
        focusRunning(session, recordsManualOpen: recordsManualOpen)
    }

    private func delaysFocusForStartPreflight(
        _ session: WorkspaceSession,
        recordsManualOpen: Bool,
        skipsStartPreflight: Bool,
    ) -> Bool {
        guard !skipsStartPreflight, recordsManualOpen else { return false }
        return requestStartPreflight(
            for: session,
            resume: .focus(recordsManualOpen: recordsManualOpen),
        )
    }

    private func restoreFocusedSession(
        _ session: WorkspaceSession, recordsManualOpen: Bool, requiresFreshLaunch: Bool,
    ) {
        Task {
            await restore(
                session, focusAfterRestore: true,
                resumes: recordsManualOpen && runtimeStore.runtime(for: session.id)?.lifecycle.isRunning != true,
                recordsManualOpen: recordsManualOpen,
                stillWanted: requiresFreshLaunch ? { candidate in
                    workspaceSessions.contains {
                        $0.projectID == candidate.projectID
                            && RuntimeSwitchSourceBinding($0) == RuntimeSwitchSourceBinding(candidate)
                    }
                } : nil,
            )
        }
    }

    private func focusStoppedSession(_ session: WorkspaceSession, recordsManualOpen: Bool) -> Bool {
        guard scopeStopped(session) else { return false }
        if recordsManualOpen {
            reopenStoppedSession(session)
        }
        return true
    }

    func focusRunning(_ session: WorkspaceSession, recordsManualOpen: Bool = true) {
        guard windowRegistry.claim(session.id, for: currentWindowID) else {
            projectNotice = ProjectNotice(
                title: String(localized: "Session in anderem Fenster aktiv", bundle: .main),
                message: String(
                    localized: "Schließe das Hauptfenster, bevor du diese Session hier übernimmst.",
                    bundle: .main,
                ),
            )
            return
        }
        let requestedOwnerID = UUID()
        if runtimeStore.materialize(session) != nil {
            guard runtimeStore.transferAttachment(
                sessionID: session.id,
                to: requestedOwnerID,
            ) else {
                projectNotice = ProjectNotice(
                    title: String(localized: "Session konnte nicht fokussiert werden", bundle: .main),
                    message: String(
                        localized: "Die bisherige Terminalansicht bleibt aktiv. Versuche den Wechsel erneut.",
                        bundle: .main,
                    ),
                )
                return
            }
        }
        CockpitSessionResults.shared.markSeen(session.id)
        gridReturn.enterFocus(in: destination)
        selectedSessionID = session.id.rawValue
        searchFieldFocused = false
        focusedOwnerID = requestedOwnerID
        focusedSessionID = session.id.rawValue
        if recordsManualOpen {
            recentWorkspace.recordManualOpen(.session(session.id))
        }
        persistWindowLayout()
    }

    func dismissFocusedSession() {
        if let focusedSessionID, let focusedOwnerID {
            runtimeStore.detach(
                sessionID: SessionID(rawValue: focusedSessionID),
                ownerID: focusedOwnerID,
            )
        }
        let snapshot = gridReturn.leaveFocus(in: destination)
        focusedSessionID = nil
        focusedOwnerID = nil
        persistWindowLayout()
        if let snapshot {
            returnGridSelection(to: snapshot)
        }
    }

    /// Waits for the action that left focus: opening the history right after reads the selection as its target.
    private func returnGridSelection(to snapshot: SessionGridReturnSnapshot) {
        Task { @MainActor in
            guard focusedSessionID == nil else { return }
            selectedSessionID = SessionGridScroll.returningSelection(
                previous: snapshot.selectedSessionID,
                current: selectedSessionID,
                visible: filteredSessions.map(\.id.rawValue),
                historyShown: showsSessionHistory,
            )
        }
    }

    func windowFrameChanged(_ frame: CGRect) {
        restoredWindowFrame = frame
        persistWindowLayout()
    }

    func persistWindowLayout() {
        let selectedProjectID: ProjectID? = switch destination {
        case let .project(projectID): projectID
        case .allProjects, .favorites, .recent, .agents, .history: nil
        }
        persistenceController.scheduleLayoutPersist(
            sidebarMode: sidebarMode,
            selectedProjectID: selectedProjectID,
            focusedSessionID: focusedSessionID.map { SessionID(rawValue: $0) },
            frame: restoredWindowFrame,
            sessionTileLayouts: persistedSessionTileLayouts,
        )
    }

    /// One resize can change a whole row; its sizes are written together.
    func resizeSessionTiles(_ layouts: [UUID: SessionTileLayoutPreference]) {
        let current = visibleTileLayouts
        let changed = layouts.filter { current[$0.key] != $0.value }
        guard !changed.isEmpty else { return }
        setTileLayouts(changed)
    }

    /// Gives every visible tile the same arranged size in one layout write.
    func arrangeSessionTiles(_ sessions: [WorkspaceSession], _ preference: SessionTileLayoutPreference) {
        setTileLayouts(Dictionary(sessions.map { ($0.id.rawValue, preference) }) { first, _ in first })
    }

    private var persistedSessionTileLayouts: [PersistedSessionTileLayout] {
        sessionTileLayouts
            .map { $0.value.persisted(SessionID(rawValue: $0.key)) }
            .sorted { $0.sessionID.rawValue.uuidString < $1.sessionID.rawValue.uuidString }
    }
}
