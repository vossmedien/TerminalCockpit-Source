import CodexAPI
import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature
import SessionFeature

@MainActor
enum CockpitIndependentHandoffs {
    static var inFlight = Set<SessionID>()
}

extension CockpitRootView {
    /// The source remains open, with its identity, runtime, goal and input state untouched.
    func createIndependentHandoff(
        from source: WorkspaceSession, request: PendingSessionHandoff, target: SessionRuntimeTarget,
        preview: RuntimeSwitchPreview? = nil,
    ) async throws {
        guard CockpitIndependentHandoffs.inFlight.insert(source.id).inserted else {
            throw ClaudeMigrationError("Für diese Quellkachel wird bereits eine neue Session vorbereitet.")
        }
        defer { CockpitIndependentHandoffs.inFlight.remove(source.id) }
        try validateIndependentSource(source)
        let selection = SessionModelSelection(
            model: target.model, reasoningEffort: target.reasoningEffort ?? source.reasoning,
        )
        // Context goes to the target provider: the saving mode's effect check runs before any copy or
        // start, exactly as at every other start (ADR 0057 point 4, review 6 blocker 2).
        try await requireStartSpendingAllowed(
            projectID: source.projectID, provider: spendingProvider(of: target)?.rawValue,
            model: target.model, effort: target.reasoningEffort ?? source.reasoning, account: target.accountID,
            delegation: "handoff:\(source.id.rawValue.uuidString)",
        )
        if target.provider != .claude {
            try await validateClaudeMigrationTarget(target.accountID, selection: selection)
        }
        projectNotice = ProjectNotice(
            title: "Neue Session vorbereiten",
            message: "Der laufende Quellturn wird abgewartet; die Kachel bleibt geöffnet.",
        )
        let snapshot = try await independentSnapshot(source, request: request, target: target, preview: preview)
        try validateIndependentSource(source)
        let destination = try await independentHandoffDestination(source)
        var continuation = IndependentHandoffContext.continuation(snapshot.context)
        if !isChat(source), destination.draft.path != source.path {
            continuation += "\n\n" + missingWorkingDirectoryNote(old: source.path, new: destination.draft.path)
        }
        let tile = try await launchIndependentHandoff(
            source: source, destination: destination.draft, target: target, selection: selection,
            context: snapshot.context, archivePath: snapshot.archivePath, continuation: continuation,
        )
        rememberIndependentChat(tile, shortID: destination.chatID, target: target, path: destination.draft.path)
        projectNotice = ProjectNotice(
            title: "Neue Zielsession erstellt",
            message: "Die Quellkachel bleibt erhalten. Der Fortsetzungsauftrag wartet auf die native Zielsession; "
                + "sie bestätigt die gelesene Kontextübernahme.",
        )
        await refreshSessionCatalog()
    }

    private func validateIndependentSource(_ source: WorkspaceSession) throws {
        guard workspaceSessions.contains(where: {
            $0.id == source.id && $0.threadID == source.threadID && $0.accountID == source.accountID
                && $0.path == source.path
        }) else {
            throw ClaudeMigrationError("Die Quellkachel wurde inzwischen geändert. Öffne ihre Zielwahl erneut.")
        }
    }

    private func independentHandoffDestination(
        _ source: WorkspaceSession,
    ) async throws -> (draft: WorkspaceSession, chatID: String?) {
        guard isChat(source), let container = projectController.chatContainer else {
            // The source keeps its folder; only the new session continues in the fallback.
            let fallback = await fallbackWorkingDirectory(for: source)
            return (fallback.map(source.withWorkingDirectory) ?? source, nil)
        }
        let shortID = ChatStore.shortID()
        let path = try await makeChatFolder(title: source.session + " – Übernahme", shortID: shortID, in: container)
        return (source.withWorkingDirectory(path), shortID)
    }

    private func launchIndependentHandoff(
        source: WorkspaceSession, destination: WorkspaceSession, target: SessionRuntimeTarget,
        selection: SessionModelSelection, context: CodexHandoffContext, archivePath: String, continuation: String,
    ) async throws -> SessionID {
        if target.provider == .claude {
            guard let project = projectController.projects.first(where: { $0.id == destination.projectID }),
                  ClaudeAccountsController.shared.account(target.accountID) != nil
            else { throw SessionCommandError.accountUnavailable }
            return try await launchClaudeSession(
                .init(
                    accountID: target.accountID, model: selection.model, effort: selection.reasoningEffort,
                    permissions: source.permissions, workingDirectory: destination.path,
                ), directory: URL(fileURLWithPath: destination.path), project: project, firstMessage: continuation,
            )
        }
        guard let commands = sessionCommands, let sourceThreadID = source.threadID else {
            throw SessionCommandError.missingThreadID
        }
        let launch = try await commands.startIndependentHandoff(
            source: .init(threadID: sourceThreadID, sessionName: source.session, accountName: source.account),
            targetAccountID: target.accountID, workingDirectory: URL(fileURLWithPath: destination.path),
            selection: selection, permissions: source.permissions, memory: source.memory, context: context,
        )
        return try await installIndependentCodexHandoff(
            launch, source: source, destination: destination, archivePath: archivePath,
            continuation: continuation, commands: commands,
        )
    }

    private func installIndependentCodexHandoff(
        _ launch: CodexSessionLaunch, source: WorkspaceSession, destination: WorkspaceSession,
        archivePath: String, continuation: String, commands: SessionCommandCoordinator,
    ) async throws -> SessionID {
        var preparedTile: SessionID?
        let origin = PersistedHandoffOrigin(
            threadID: source.threadID ?? "", accountID: source.accountID,
            sessionName: source.session, accountName: source.account,
        )
        do {
            return try await place(launch, from: destination, placement: .newTile, handoffOrigin: origin) { created in
                preparedTile = created.id
                ClaudeMigrationReceipts.save(.init(
                    sourceThreadID: source.threadID ?? "", sourceAccountID: source.accountID,
                    targetAccountID: created.accountID, targetThreadID: created.threadID ?? "",
                    archivePath: archivePath, continuation: continuation,
                ), for: created.id)
                CockpitWorkerLinks.shared.queue(continuation, for: created.id)
            }
        } catch let failure {
            if let preparedTile {
                CockpitWorkerLinks.shared.removeInput(continuation, for: preparedTile)
                ClaudeMigrationReceipts.remove(preparedTile)
            }
            do { try await commands.rollbackIndependentHandoff(launch) } catch {
                throw SessionHandoffError.rollbackFailed(
                    targetThreadID: launch.threadID ?? "unbekannt", reason: failure.localizedDescription,
                )
            }
            throw failure
        }
    }

    private func rememberIndependentChat(
        _ tile: SessionID, shortID: String?, target: SessionRuntimeTarget, path: String,
    ) {
        guard let shortID else { return }
        var record = OrchestratorWorker(provider: target.provider.rawValue, worktree: path, branch: nil, tile: tile)
        record.isChat = true
        record.startedAt = nil
        CockpitOrchestratorWorkers.remember(record, delegation: CockpitChats.reportID(shortID))
    }
}
