import CoreDomain
import Foundation
import MacIntegration
import PersistenceAPI
import ProjectFeature
import SessionFeature

/// What "Neuer Chat" starts with: provider, model and effort, chosen as for a session.
enum ChatChoice {
    /// Account, model and effort, permissions and memory of a Codex (or DeepSeek) chat.
    case codex(AccountID, SessionModelSelection, SessionPermissionConfiguration, MemoryPackConfiguration)
    case claude(ClaudeSessionChoice)
}

/// One chat in the sidebar: its tile, whether that is open, its status and its provider.
struct SidebarChat: Identifiable {
    let session: WorkspaceSession
    let isOpen: Bool
    let status: SessionStatus
    let provider: String

    var id: SessionID {
        session.id
    }
}

/// The project-independent chats and what the sidebar can do with them (ADR 0026).
struct SidebarChats {
    let chats: [SidebarChat]
    let newChat: () -> Void
    let open: (WorkspaceSession) -> Void
    let close: (WorkspaceSession) -> Void
    let rename: (WorkspaceSession, String) -> Void
    let reveal: (WorkspaceSession) -> Void
    /// `trashesFolder` only after the user chose it explicitly; otherwise the files stay.
    let delete: (WorkspaceSession, _ trashesFolder: Bool) -> Void
}

extension CockpitRootView {
    /// A tile of the chats container that is no helper of another tile: listed under "Chats", and
    /// never closed or removed by the Cockpit on its own (ADR 0026).
    func isChat(_ session: WorkspaceSession) -> Bool {
        CockpitChats.isChat(
            session, container: projectController.chatContainer?.id,
            isHelper: CockpitWorkerLinks.shared.links[session.id] != nil,
        )
    }

    /// Any session of the chats container, a chat's helpers included: publishing wording is the user's.
    func isChatSession(_ id: SessionID) -> Bool {
        guard let container = projectController.chatContainer else { return false }
        return windowRegistry.containsSession { $0.id == id && $0.projectID == container.id }
    }

    /// Opens the new-session sheet for a chat: provider, model and effort, no folder choice.
    func newChat() {
        guard let container = projectController.chatContainer else {
            showSessionError(CockpitChats.notReady)
            return
        }
        requestNewSession(in: projectSessionDraft(for: container), purpose: .newChat)
    }

    func startChat(
        title: String = CockpitChats.defaultTitle(),
        choice: ChatChoice,
        agentMode: NativeAgentMode = .standard,
    ) {
        let mode = agentMode != .standard ? agentMode : consumeDirectChatMode(for: choice)
        Task {
            do {
                _ = try await launchChat(title: title, choice: choice, agentMode: mode)
            } catch {
                showSessionError(error)
            }
        }
    }

    /// Makes the chat's folder off the main actor, starts the session there and records the chat,
    /// so its reports reach the orchestrator's chat under the ID its rules name.
    func launchChat(
        title: String, choice: ChatChoice, agentMode: NativeAgentMode = .standard,
    ) async throws -> SessionID {
        guard let container = projectController.chatContainer else { throw CockpitChats.notReady }
        let shortID = ChatStore.shortID(), reportID = CockpitChats.reportID(shortID)
        let folder = try await makeChatFolder(title: title, shortID: shortID, in: container)
        let tile: SessionID
        let provider: WorkerProvider
        switch choice {
        case let .codex(accountID, selection, permissions, memory):
            CockpitLastSessionSettings.remember(.init(
                accountID: accountID, model: selection.model, reasoningEffort: selection.reasoningEffort,
                permissions: permissions, memory: memory,
            ), for: container.id)
            let draft = projectSessionDraft(for: container).retargeted(to: container, workingDirectory: folder)
            tile = try await launchCodexSession(
                in: draft, workingDirectory: folder, accountID: accountID, selection: selection,
                permissions: permissions, memory: memory,
            )
            provider = accountController.accounts.contains { $0.id == accountID && $0.usageProvider == .deepseek }
                ? .deepseek : .codex
        case let .claude(choice):
            CockpitLastSessionSettings.remember(.init(
                accountID: choice.accountID, model: choice.model, reasoningEffort: choice.effort,
                permissions: choice.permissions, memory: .disabled, provider: CockpitLastSessionSettings.claudeProvider,
            ), for: container.id)
            let inFolder = ClaudeSessionChoice(
                accountID: choice.accountID, model: choice.model, effort: choice.effort,
                permissions: choice.permissions, workingDirectory: folder,
                startsInPlan: choice.startsInPlan || agentMode == .plan,
            )
            tile = try await launchClaudeSession(
                inFolder, directory: URL(fileURLWithPath: folder), project: container, agentMode: agentMode,
            )
            provider = .claude
        }
        await recordStartedChat(
            tile: tile, title: title, folder: folder, provider: provider, reportID: reportID, agentMode: agentMode,
        )
        return tile
    }

    private func consumeDirectChatMode(for choice: ChatChoice) -> NativeAgentMode {
        switch choice {
        case let .codex(accountID, _, _, _):
            CockpitSessionAgentModes.shared.takeDirectStart(accountID: accountID)?.mode ?? .standard
        case let .claude(claudeChoice):
            claudeChoice.agentMode != .standard ? claudeChoice.agentMode
                : CockpitSessionAgentModes.shared.takeDirectStart(accountID: claudeChoice.accountID)?.mode
                ?? (claudeChoice.startsInPlan ? .plan : .standard)
        }
    }

    private func recordStartedChat(
        tile: SessionID, title: String, folder: String, provider: WorkerProvider,
        reportID: String, agentMode: NativeAgentMode,
    ) async {
        CockpitSessionAgentModes.shared.set(agentMode, for: tile)
        if provider != .claude, agentMode == .plan {
            CockpitPlanStart.pendingCodexPlans.insert(tile)
        }
        await retitle(tile, to: title)
        var record = OrchestratorWorker(provider: provider.rawValue, worktree: folder, branch: nil, tile: tile)
        record.retainsPendingReportHistory = true
        record.isChat = true
        // The user's own chat ends when they close it; only its reports go to the orchestrator.
        record.startedAt = nil
        CockpitOrchestratorWorkers.remember(record, delegation: reportID)
    }

    /// A new folder under the container with the rules for every CLI, made off the main actor.
    func makeChatFolder(
        title: String, shortID: String, in container: PersistedProject,
        authorize: (@Sendable () throws -> Void)? = nil,
    ) async throws -> String {
        let store = ChatStore(root: URL(fileURLWithPath: container.canonicalPath, isDirectory: true))
        let rules = CockpitChats.rules(reportID: CockpitChats.reportID(shortID))
        let files = RuntimeProviderCatalog.instructionFiles
        return try await Task.detached(priority: .userInitiated) {
            try store.makeChatFolder(title: title, shortID: shortID, rules: rules, files: files, authorize: authorize)
                .path
        }.value
    }

    /// The chat's title is its session title; renaming never moves its folder.
    func retitle(_ tile: SessionID, to title: String) async {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = workspaceSessions.firstIndex(where: { $0.id == tile }) else { return }
        SessionDisplayName.rememberManualTitle(trimmed, for: tile)
        let renamed = workspaceSessions[index].renamed(to: trimmed)
        workspaceSessions[index] = renamed
        runtimeStore.runtime(for: tile)?.updateDescriptor(renamed)
        await persistSessionsAndTiles()
        // A Codex thread carries the name too, so its catalog shows the same title.
        if !renamed.isClaudeSession, renamed.threadID != nil, let reference = modelSwitchReference(for: renamed) {
            try? await sessionCommands?.rename(reference, to: trimmed)
        }
    }

    /// Clicking a chat opens it again and shows it; a stopped one starts in its folder.
    func openChat(_ session: WorkspaceSession, skipsStartPreflight: Bool = false) {
        let current = allWorkspaceSessions.first { $0.id == session.id } ?? session
        if !skipsStartPreflight,
           requestStartPreflight(for: current, resume: .openChat, startsFresh: true) {
            return
        }
        if !workspaceTiles.isVisible(session.id) {
            reopenTile(for: session)
        }
        if runtimeStore.runtime(for: current.id)?.lifecycle.isRunning == true || current.restoration != .none {
            focus(current, recordsManualOpen: true, skipsStartPreflight: true)
            return
        }
        // A Codex chat started in this run would rerun its fresh start, an empty conversation the tile's
        // thread knows nothing of; it resumes its own thread instead. An imported account's review stays.
        if !current.isClaudeSession, current.threadID != nil, !requiresImportedSessionReview(current) {
            Task { await restore(current.awaitingRestoration(), focusAfterRestore: true, resumes: true) }
            return
        }
        retryStoppedSession(for: current, skipsStartPreflight: true)
        if !current.isClaudeSession {
            focus(current, recordsManualOpen: true, skipsStartPreflight: true)
        }
    }

    /// A chat's question names the chat, not its container: with several chats asking for approvals
    /// at once, the card, the notification and the iPhone say which one asks.
    func namingChat(_ question: CockpitQuestion) -> CockpitQuestion {
        guard let chat = workspaceSessions.first(where: { $0.id == question.sessionID }),
              chat.projectID == projectController.chatContainer?.id
        else { return question }
        var named = question
        named.askerLabel = CockpitChats.askerLabel(chat.session)
        return named
    }

    func revealChatFolder(_ session: WorkspaceSession) {
        ProjectExternalOpener().revealInFinder(URL(fileURLWithPath: session.path, isDirectory: true))
    }

    /// Every chat, open or closed, newest first, for the sidebar's list.
    func sidebarChats(statuses: [SessionID: SessionStatus]) -> SidebarChats {
        let deepSeek = Set(accountController.accounts.filter { $0.usageProvider == .deepseek }.map(\.id))
        let chats = workspaceSessions.filter(isChat).sorted { $0.displayedActivityAt > $1.displayedActivityAt }
            .map { session in
                SidebarChat(
                    session: session, isOpen: workspaceTiles.isVisible(session.id),
                    status: statuses[session.id] ?? .checking,
                    provider: RuntimeProviderCatalog.title(
                        RuntimeProviderCatalog.provider(of: session.accountID, deepSeekAccountIDs: deepSeek),
                    ),
                )
            }
        return SidebarChats(
            chats: chats, newChat: newChat, open: { openChat($0) }, close: { closeTile(for: $0) },
            rename: { session, title in Task { await retitle(session.id, to: title) } },
            reveal: revealChatFolder, delete: deleteChat,
        )
    }

    /// "Löschen": the chat stops and its tile and session go, so it leaves the list; its folder stays
    /// unless the user chose the Trash for it as well and no other tile still works in it.
    func deleteChat(_ session: WorkspaceSession, trashesFolder: Bool) {
        let previousHot = workspaceSessions
        let previousArchived = windowRegistry.archivedSessions
        let previousTiles = workspaceTiles
        let others = allWorkspaceSessions.filter { $0.id != session.id }.map(\.path)
        let folderInUse = trashesFolder && CockpitChats.folderInUse(session.path, byOthers: others)
        Task {
            if let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.isRunning {
                try? await runtime.lifecycle.stop()
            }
            windowRegistry.removeSessions { $0.id == session.id }
            workspaceTiles.remove(sessionID: session.id)
            sessionTileLayouts.removeValue(forKey: session.id.rawValue)
            guard await persistSessionsAndTiles() else {
                windowRegistry.restore(hot: previousHot, archived: previousArchived)
                workspaceTiles = previousTiles
                showSessionError(SessionCommandUIError.persistenceUnavailable)
                return
            }
            runtimeStore.remove(session.id)
            windowRegistry.release(session.id, for: currentWindowID)
            persistWindowLayout()
            CockpitOrchestratorWorkers.forget(tile: session.id)
            CockpitClosedTiles.forget(session.id)
            if folderInUse {
                projectNotice = ProjectNotice(
                    title: String(localized: "Ordner bleibt erhalten", bundle: .main),
                    message: String(
                        localized: """
                        „\(session.session)“ ist gelöscht; sein Ordner bleibt, weil eine andere Kachel \
                        darin arbeitet.
                        """,
                        bundle: .main,
                    ),
                )
            } else if trashesFolder, let container = projectController.chatContainer {
                await trashChatFolder(session.path, root: container.canonicalPath)
            }
        }
    }

    private func trashChatFolder(_ path: String, root: String) async {
        let store = ChatStore(root: URL(fileURLWithPath: root, isDirectory: true))
        do {
            try await Task.detached(priority: .utility) {
                try store.trash(URL(fileURLWithPath: path, isDirectory: true))
            }.value
        } catch {
            showSessionError(error)
        }
    }
}
