import CockpitInboxFeature
import CodexAPI
import CoreDomain
import Foundation
import ModelFeature
import PersistenceAPI
import SessionFeature

extension CockpitRootView {
    func requestNewSession(in current: WorkspaceSession, purpose: PendingModelSelection.Purpose = .newSession) {
        // Every "new session" from a chat (tile menu, ⌘N, empty state) is a new chat: a second session in
        // a chat's folder would share its rules, report ID and Trash (ADR 0026).
        if case .newSession = purpose, current.projectID == projectController.chatContainer?.id {
            newChat()
            return
        }
        let accounts = accountController.accounts.compactMap { account -> CodexAccountDescriptor? in
            guard account.status.permitsSessionCreation else { return nil }
            return CodexAccountDescriptor(id: account.id, name: account.alias)
        }
        let allowsAutomaticClaude: Bool = if case .newSession = purpose {
            !ClaudeAccountsController.shared.accounts.isEmpty
        } else {
            false
        }
        guard !accounts.isEmpty || allowsAutomaticClaude else {
            openAuthenticationRecovery(for: current)
            return
        }
        let project = projectController.projects.first { $0.id == current.projectID }
        let rootPath = project?.canonicalPath ?? current.path
        let workingDirectory = preferredWorkingDirectory(
            for: current.projectID,
            current: current.path,
            fallback: rootPath,
        )
        pendingModelSelection = PendingModelSelection(
            session: current.withWorkingDirectory(workingDirectory),
            purpose: purpose,
            newSessionPermissions: projectDefaultPermissions(for: current.projectID),
            availableAccounts: accounts,
            projectRootPath: rootPath,
            recentWorkingDirectories: recentWorkingDirectories(for: current.projectID),
            deepSeekAccountIDs: Set(accountController.accounts.filter { $0.usageProvider == .deepseek }.map(\.id)),
            xAIAccountIDs: Set(accountController.accounts.filter { $0.usageProvider == .xai }.map(\.id)),
        )
        // Parallel work in one checkout gets in each other's way; suggest a separate worktree. A chat
        // has a folder of its own instead.
        guard pendingModelSelection?.isNewChat == false else { return }
        pendingModelSelection?.suggestsWorktree = workspaceSessions.contains { other in
            other.projectID == current.projectID && runtimeStore.runtime(for: other.id)?.lifecycle.isRunning == true
        }
    }

    func requestNewSession(in project: PersistedProject) {
        requestNewSession(in: projectSessionDraft(for: project))
    }

    func requestNewSession(in current: WorkspaceSession, project: PersistedProject) {
        let workingDirectory = preferredWorkingDirectory(
            for: project.id,
            current: nil,
            fallback: project.canonicalPath,
        )
        requestNewSession(in: current.retargeted(
            to: project,
            workingDirectory: workingDirectory,
        ))
    }

    func projectSessionDraft(for project: PersistedProject) -> WorkspaceSession {
        let usable = accountController.accounts.filter(\.status.permitsSessionCreation)
        let lastUsed = CockpitLastSessionSettings.load(for: project.id)?.accountID
        let preferredAccount = usable.first { $0.id == lastUsed } ?? usable.first
            ?? accountController.accounts.first
        let provider: RuntimeProviderID = switch preferredAccount?.usageProvider {
        case .deepseek: .deepSeek
        case .xai: .xAI
        default: .codex
        }
        return WorkspaceSession(
            id: SessionID(),
            threadID: nil,
            projectID: project.id,
            accountID: preferredAccount?.id ?? AccountID(),
            project: project.name,
            session: String(localized: "Neue Session", bundle: .main),
            account: preferredAccount?.alias ?? String(localized: "Account auswählen", bundle: .main),
            model: "Standardmodell",
            reasoning: "Standard",
            permissions: projectDefaultPermissions(for: project.id),
            path: project.canonicalPath,
            activity: .ready,
            transcript: [],
            provider: provider,
        )
    }

    func applyModelSelection(
        _ request: PendingModelSelection,
        accountID: AccountID,
        selection: ModelSelection,
        permissions: SessionPermissionConfiguration,
        memory: MemoryPackConfiguration,
        turnPolicy: SessionHandoffTurnPolicy,
        workingDirectory: String,
        agentMode: NativeAgentMode = .standard,
    ) {
        pendingModelSelection = nil
        let commandSelection = SessionModelSelection(
            model: selection.model.model,
            reasoningEffort: selection.reasoningEffort,
        )
        switch request.purpose {
        case .newSession:
            startSelectedSession(
                request, accountID: accountID, selection: commandSelection, permissions: permissions,
                memory: memory, workingDirectory: workingDirectory, agentMode: agentMode,
            )
        case .newChat:
            startChat(choice: .codex(accountID, commandSelection, permissions, memory), agentMode: agentMode)
        case let .existingSession(reference):
            switchModel(
                for: request.session, reference: reference, selection: commandSelection, turnPolicy: turnPolicy,
            )
        }
    }

    private func startSelectedSession(
        _ request: PendingModelSelection, accountID: AccountID, selection: SessionModelSelection,
        permissions: SessionPermissionConfiguration, memory: MemoryPackConfiguration, workingDirectory: String,
        agentMode: NativeAgentMode = .standard,
    ) {
        let directory = SessionWorkingDirectoryPath.canonicalURL(workingDirectory)
        guard let project = sessionProject(for: directory) else {
            showSessionErrorMessage(
                String(localized: "Das Startverzeichnis gehört zu keinem registrierten Projekt. ", bundle: .main)
                    + String(
                        localized: "Wähle den Ordner erneut oder füge ihn ausdrücklich als Projekt hinzu.",
                        bundle: .main,
                    ),
            )
            return
        }
        CockpitLastSessionSettings.remember(.init(
            accountID: accountID, model: selection.model,
            reasoningEffort: selection.reasoningEffort, permissions: permissions, memory: memory,
        ), for: project.id)
        let mode = agentMode != .standard
            ? agentMode
            : (CockpitSessionAgentModes.shared.takeDirectStart(accountID: accountID)?.mode ?? .standard)
        createSession(
            in: request.session.retargeted(to: project, workingDirectory: directory.path),
            workingDirectory: directory.path, accountID: accountID, selection: selection,
            permissions: permissions, memory: memory, agentMode: mode,
        )
    }

    func recentWorkingDirectories(for projectID: ProjectID) -> [String] {
        var seen = Set<String>()
        return workspaceSessions
            .filter { $0.projectID == projectID }
            .sorted { $0.updatedAt > $1.updatedAt }
            .compactMap { session in
                let path = SessionWorkingDirectoryPath.standardizedURL(session.path).path
                return seen.insert(path).inserted ? path : nil
            }
    }

    func preferredWorkingDirectory(
        for projectID: ProjectID,
        current: String?,
        fallback: String,
    ) -> String {
        let candidates = [current].compactMap(\.self) + recentWorkingDirectories(for: projectID) + [fallback]
        return candidates.first ?? fallback
    }

    func switchModel(
        for current: WorkspaceSession,
        reference: ProjectSessionReference,
        selection: SessionModelSelection,
        turnPolicy: SessionHandoffTurnPolicy,
    ) {
        guard current.model != selection.model || current.reasoning != selection.reasoningEffort else {
            projectNotice = ProjectNotice(
                title: String(localized: "Modell unverändert", bundle: .main),
                message: String(
                    localized: "Diese Kachel verwendet bereits die gewählte Modellkonfiguration.", bundle: .main,
                ),
            )
            return
        }
        Task {
            do {
                try await applySessionModelSwitch(
                    current,
                    reference: reference,
                    selection: selection,
                    policy: turnPolicy,
                )
                if let updated = windowRegistry.hotSession(for: current.id) {
                    rememberNativeControlSelection(updated)
                }
                projectNotice = ProjectNotice(
                    title: String(localized: "Modell gewechselt", bundle: .main),
                    message: modelSwitchMessage(selection),
                )
                await refreshSessionCatalog()
            } catch {
                showSessionError(error)
            }
        }
    }

    func modelSwitchReference(for session: WorkspaceSession) -> ProjectSessionReference? {
        guard let threadID = session.threadID else { return nil }
        let catalogReference = sessionCatalogController.entries(for: session.path).first {
            $0.threadID == threadID && $0.account.id == session.accountID
        }
        return ProjectSessionReference(
            threadID: threadID,
            account: CodexAccountDescriptor(id: session.accountID, name: session.account),
            title: session.session,
            lastTask: catalogReference?.lastTask ?? "",
            status: catalogReference?.status ?? .idle,
            model: session.model,
            modelProvider: catalogReference?.modelProvider ?? "",
            branch: catalogReference?.branch,
            workingDirectory: session.path,
            updatedAt: session.updatedAt,
            archived: false,
            reachability: catalogReference?.reachability ?? .available,
            reasoning: session.reasoning,
            permissions: session.permissions,
            memory: session.memory,
            sessionID: catalogReference?.sessionID,
            forkedFromThreadID: catalogReference?.forkedFromThreadID,
            parentThreadID: catalogReference?.parentThreadID,
            source: catalogReference?.source ?? .unknown,
        )
    }

    func modelSwitchMessage(_ selection: SessionModelSelection) -> String {
        String(localized: "Thread und Projekt wurden beibehalten; neue Turns verwenden ", bundle: .main)
            + "\(selection.model) · \(selection.reasoningEffort)."
    }
}
