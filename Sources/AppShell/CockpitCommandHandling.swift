import CoreDomain
import Foundation
import TerminalAPI

extension CockpitRootView {
    var commandActions: CockpitCommandActions {
        commandActions(visible: filteredSessions)
    }

    func commandActions(visible: [WorkspaceSession]) -> CockpitCommandActions {
        let session = Self.commandSession(
            workspaceSessions, visible: visible, focused: focusedSessionID, selected: selectedSessionID,
        )
        let runtime = session.flatMap { runtimeStore.runtime(for: $0.id) }
        return CockpitCommandActions(
            activeSessionName: session?.session,
            newSessionContextName: session?.project ?? contextualNewSessionProject?.name,
            visibleTileCount: visible.count,
            canInterruptSession: runtime?.lifecycle.state.isInteractive == true,
            canStopSession: runtime?.lifecycle.isRunning == true,
            canDictate: session.map { canDictate(in: $0) } ?? false,
            canFocusSearch: focusedSessionID == nil,
            canReturnToOverview: focusedSessionID != nil,
            hasClosedTile: !workspaceTiles.closedSessions(in: allWorkspaceSessions).isEmpty,
            automationAvailable: automation != nil,
            canReleaseHeldLaunchWork: recoveryDecisionGate.canReleaseHeldWork,
            isPrimaryWindow: isPrimaryWindow,
            handler: performCommand,
        )
    }

    var isPrimaryWindow: Bool {
        windowRegistry.isPrimary(currentWindowID)
    }

    func registerWindow() {
        if let id = UUID(uuidString: windowIDRaw), windowRegistry.isRetired(id) {
            windowIDRaw = UUID().uuidString
        }
        guard let id = UUID(uuidString: windowIDRaw) else {
            let replacement = UUID()
            windowIDRaw = replacement.uuidString
            windowRegistry.register(replacement)
            registeredWindowID = replacement
            return
        }
        guard registeredWindowID != id else { return }
        if let previousID = registeredWindowID {
            windowRegistry.replaceWindowID(previousID, with: id)
        } else {
            windowRegistry.register(id)
        }
        registeredWindowID = id
    }

    func synchronizeWindowRegistration() {
        registerWindow()
    }

    func windowDidClose() {
        guard let id = registeredWindowID else { return }
        // Closing presentation is not a user STOP. Keep the app's sole runtime/receipt owner.
        if windowRegistry.retire(id) {
            return
        }
        registeredWindowID = nil
    }

    func requirePrimaryWindow() -> Bool {
        guard isPrimaryWindow else {
            projectNotice = ProjectNotice(
                title: String(localized: "Zweitfenster ist schreibgeschützt", bundle: .main),
                message: String(
                    localized: "Sessions und Projekte werden sicher im Hauptfenster verändert.",
                    bundle: .main,
                ),
            )
            return false
        }
        return true
    }

    func choosePreferredIDE() {
        Task {
            if let path = await projectController.chooseIDE(currentPath: preferredIDEPath) {
                preferredIDEPath = path
            }
        }
    }
}

extension CockpitRootView {
    var currentWindowID: UUID {
        UUID(uuidString: windowIDRaw)
            ?? UUID(uuidString: "00000000-0000-0000-0000-000000000000")
            ?? UUID()
    }

    var activeCommandSession: WorkspaceSession? {
        Self.commandSession(
            workspaceSessions, visible: filteredSessions, focused: focusedSessionID, selected: selectedSessionID,
        )
    }

    static func commandSession(
        _ sessions: [WorkspaceSession], visible: @autoclosure () -> [WorkspaceSession], focused: UUID?, selected: UUID?,
    ) -> WorkspaceSession? {
        if let focused, let session = sessions.first(where: { $0.id.rawValue == focused }) {
            return session
        }
        let visible = visible()
        if let selected, let session = visible.first(where: { $0.id.rawValue == selected }) {
            return session
        }
        return visible.first
    }

    var activeCommandRuntime: WorkspaceSessionRuntime? {
        activeCommandSession.flatMap { runtimeStore.runtime(for: $0.id) }
    }

    func performCommand(_ command: CockpitCommandID) {
        // The palette dispatches after it closed; the window role or session may have changed.
        guard commandActions.isEnabled(command) else { return }
        if let index = command.tileIndex {
            focusTile(at: index)
            return
        }

        switch CockpitCommandRegistry.descriptor(for: command).category {
        case .workspace:
            performWorkspaceCommand(command)
        case .session:
            performSessionCommand(command)
        case .navigation:
            performNavigationCommand(command)
        case .presentation:
            performPresentationCommand(command)
        case .management:
            performManagementCommand(command)
        }
    }

    private func performWorkspaceCommand(_ command: CockpitCommandID) {
        guard command == .addProject else { return }
        Task { projectNotice = await projectController.chooseAndAddFolder() }
    }

    private func performSessionCommand(_ command: CockpitCommandID) {
        switch command {
        case .newSession:
            requestContextualNewSession()
        case .switchSession:
            if let activeCommandSession {
                commandSessionPicker = activeCommandSession
            } else {
                projectSessionBrowser = contextualNewSessionProject
            }
        case .dictate:
            requestVoiceInputForActiveSession()
        case .scheduleSessionAction:
            activeCommandSession.map(requestScheduledAction)
        default:
            performSessionLifecycleCommand(command)
        }
    }

    private func performSessionLifecycleCommand(_ command: CockpitCommandID) {
        switch command {
        case .changeAccount:
            activeCommandSession.map(requestAccountHandoff)
        case .interruptSession:
            interruptCommandSession()
        case .clearInput:
            _ = activeCommandRuntime?.lifecycle.performInputEdit(.clearInput)
        case .stopLocalProcess:
            activeCommandSession.map(stopSession)
        case .closeTile:
            activeCommandSession.map { closeTile(for: $0) }
        case .reopenClosedTile:
            reopenLastClosedTile()
        default:
            break
        }
    }

    private func performNavigationCommand(_ command: CockpitCommandID) {
        switch command {
        case .showPalette:
            showsCommandPalette = true
        case .focusSearch:
            focusSessionSearch()
        case .returnToOverview:
            dismissFocusedSession()
        default:
            break
        }
    }

    private func focusSessionSearch() {
        guard focusedSessionID == nil else {
            searchFieldFocused = false
            return
        }
        searchFieldFocused = false
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            searchFieldFocused = true
        }
    }

    private func performPresentationCommand(_ command: CockpitCommandID) {
        switch command {
        case .toggleSidebar:
            sidebarMode = sidebarMode.next
        case .sidebarExpanded:
            sidebarMode = .expanded
        case .sidebarCompact:
            sidebarMode = .compact
        case .sidebarHidden:
            sidebarMode = .hidden
        default:
            break
        }
    }

    func focusTile(at index: Int) {
        guard filteredSessions.indices.contains(index) else { return }
        let session = filteredSessions[index]
        selectedSessionID = session.id.rawValue
        focus(session)
    }

    func requestContextualNewSession() {
        if let session = activeCommandSession {
            requestNewSession(in: session)
            return
        }
        guard let project = contextualNewSessionProject else {
            projectNotice = ProjectNotice(
                title: String(localized: "Projekt auswählen", bundle: .main),
                message: String(
                    localized: "Wähle zuerst das Projekt für die neue Codex-Session.",
                    bundle: .main,
                ),
            )
            return
        }
        requestNewSession(in: project)
    }

    func interruptCommandSession() {
        guard let session = activeCommandSession else { return }
        interruptSession(session)
    }

    /// Codex with a held backend over `turn/interrupt`, otherwise the marked Ctrl-C fallback
    /// (TC#268 P4); the notice carries that receipt.
    func interruptSession(_ session: WorkspaceSession) {
        guard runtimeStore.runtime(for: session.id) != nil else { return }
        Task {
            do {
                let receipt = try await interruptRunningTurn(session, fallsBackOnNativeError: true)
                guard receipt != .nothingRunning, receipt != .nativeTurn(interrupted: false) else {
                    throw TerminalError.notRunning
                }
                projectNotice = ProjectNotice(
                    title: String(localized: "Turn unterbrochen", bundle: .main),
                    message: String(
                        localized: "\(session.session) läuft weiter und bleibt wiederaufnehmbar.",
                        bundle: .main,
                    ) + " " + receipt.detail,
                )
            } catch {
                showSessionError(error)
            }
        }
    }
}
