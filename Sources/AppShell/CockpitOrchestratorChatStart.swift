import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI
import ProjectFeature

extension CockpitRootView {
    /// `chat_starten`, or the older `session_starten` for "Allgemein": a new chat in a folder of its own
    /// for work that belongs to no project. It needs no contract, no admission and no worktree; several
    /// run in parallel, and every report reaches the orchestrator's chat (ADR 0026).
    func startChatForCoordinator(_ action: OrchestratorAction, context: ActionContext? = nil) async throws -> String {
        if let context, context.scheduledRun != nil {
            return try await startScheduledChat(action, context: context)
        }
        guard let container = projectController.chatContainer else { throw CockpitChats.notReady }
        let provider = try WorkerProvider.requested(action.provider)
        _ = try workerAccount(provider, preferring: nil)
        let title = CockpitChats.title(for: action)
        let shortID = ChatStore.shortID()
        let reportID = CockpitChats.reportID(shortID)
        let folder = try await makeChatFolder(title: title, shortID: shortID, in: container)
        let tile = try await launchWorker(
            provider, project: container, directory: folder, preferring: nil, model: action.model,
            reasoning: action.reasoning, taskClass: action.taskClass, spendingDelegation: reportID,
        )
        await retitle(tile, to: title)
        var record = OrchestratorWorker(provider: provider.rawValue, worktree: folder, branch: nil, tile: tile)
        record.retainsPendingReportHistory = true
        record.isChat = true
        record.byOrchestrator = true
        record.taskClass = action.taskClass
        CockpitOrchestratorWorkers.remember(record, delegation: reportID)
        let task = Self.withProjectPaths(action.task ?? action.goal ?? "", projects: projectController.listedProjects)
        let brief = WorkerBrief.render(
            task: task, delegationID: reportID, parentTitle: nil, directory: folder,
            branch: nil, keepsTaskList: SessionChecklistSetting.isOn, asChat: true,
        )
        queueFirstInput(
            brief,
            goal: action.goal,
            for: tile,
            provider: provider,
        )
        announceBackgroundWorker(in: container, name: title)
        CockpitOrchestrationLog.logger.notice("chat \(reportID, privacy: .public) started for the coordinator")
        return "Chat „\(title)“ gestartet: Kachel-ID \(tile.rawValue.uuidString), Ordner \(folder)."
    }

    /// The projects a chat's task names, with their folders to read; a chat without them searched the
    /// whole home folder for the repository (30.09.2026).
    static func withProjectPaths(_ task: String, projects: [PersistedProject]) -> String {
        let named = projects.filter { task.localizedCaseInsensitiveContains($0.name) }
        guard !named.isEmpty else { return task }
        let lines = named.map { "- \($0.name): \($0.canonicalPath)" }.joined(separator: "\n")
        return task + "\n\nProjekte, die du nur lesen darfst:\n" + lines
    }

    /// `session_starten` for "Allgemein", "general" or "chat" meant a chat, unless the user has a
    /// project of exactly that name.
    static func startsChat(_ action: OrchestratorAction, projects: [PersistedProject]) -> Bool {
        guard action.namesChat else { return false }
        let name = action.project?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        return !projects.contains { $0.name.lowercased() == name }
    }

    func chatHome(for action: OrchestratorAction, linkedTo parent: WorkspaceSession?) -> WorkspaceSession? {
        CockpitChats.home(for: action, parent: parent) { isChatSession($0.id) }
    }

    /// Unlinked work without a project, asked for from a chat, runs as a chat of its own.
    func startsChat(fromChat action: OrchestratorAction, origin: SessionID?) -> Bool {
        CockpitChats.startsChat(fromChat: action, originIsChat: origin.map(isChatSession) ?? false)
    }

    /// The folder of a session of the chats container, for the coordinator's view of an `@o` there.
    func chatFolder(of id: SessionID) -> String? {
        guard isChatSession(id) else { return nil }
        return workspaceSessions.first { $0.id == id }?.path
    }

    /// A step outside (an account, a post, an upload, a message out) is the user's to approve in the
    /// chat itself. A goal or message the coordinator sends a chat on a session's behalf, not on the
    /// user's, never carries one.
    func refuseOutwardStepIntoChat(_ action: OrchestratorAction, origin: SessionID?, userDirected: Bool) throws {
        let target = try? requireSession(action.session, origin: origin)
        guard CockpitChats.refusesOutwardStep(
            action, userDirected: userDirected, fromSession: origin != nil,
            intoChat: target.map { isChatSession($0.id) } ?? false,
        ) else { return }
        CockpitOrchestrationLog.logger.notice("outward step into a chat refused: the user approves it there")
        throw NativeControlError(CockpitChats.outwardStepRefusal)
    }

    /// The goal and message of an answer to a chat's "@o": without the user's typed keys, one that asks
    /// for a step outside is dropped like the same action would be refused.
    func admittedInputs(_ result: OrchestrationSessionRequestResult, to session: WorkspaceSession, userDirected: Bool)
        -> (goal: String?, message: String?, refused: Bool) {
        let intoChat = isChatSession(session.id)
        let refuses = { (text: String?) in
            text.map {
                CockpitChats.refusesOutwardStep($0, userDirected: userDirected, fromSession: true, intoChat: intoChat)
            } ?? false
        }
        let (goal, message) = (refuses(result.goal) ? nil : result.goal, refuses(result.message) ? nil : result.message)
        let refused = goal != result.goal || message != result.message
        if refused {
            CockpitOrchestrationLog.logger.notice("outward step into a chat refused: the user approves it there")
        }
        return (goal, message, refused)
    }
}

extension CockpitRootView {
    /// The project a coordinator-started worker belongs to: the chats container for a chat's helper.
    func workerProject(
        _ action: OrchestratorAction, parent: WorkspaceSession?, origin: SessionID?, inChat: Bool,
    ) throws -> PersistedProject {
        let originSession = origin.flatMap { id in workspaceSessions.first { $0.id == id } }
        guard let project = inChat
            ? projectController.chatContainer
            : Self.resolveProject(
                action.project, in: projectController.listedProjects, preferred: (parent ?? originSession)?.projectID,
            )
        else { throw OrchestratorActionError.projectUnknown(action.project ?? "") }
        return project
    }
}
