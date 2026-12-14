import ClaudeCLIAdapter
import CoreDomain
import Foundation
import SessionFeature

/// Takeover and continue paths keep going when a tile's folder is gone, typically a worker worktree
/// removed after its integration. They continue in the project's canonical folder (or the nearest
/// existing folder inside the project) and store it on the tile; thread, account and goal stay bound.
/// Deliberately no fresh worktree: after an integration its branch is usually deleted too, and
/// recreating checkouts from a resume path would add a Git mutation to every reopen. The visible
/// note tells user and agent that the work now runs in the main checkout.
extension CockpitRootView {
    /// The replacement folder for this tile, or `nil` when its folder exists or the project is gone.
    func fallbackWorkingDirectory(for session: WorkspaceSession) async -> String? {
        guard let root = projectController.projects.first(where: { $0.id == session.projectID })?.canonicalPath
        else { return nil }
        let path = session.path
        return await Task.detached(priority: .utility) {
            SessionWorkingDirectoryPath.fallback(forMissing: path, projectRoot: root) {
                WorkspaceRestoreBuilder.directoryExists($0, fileManager: .default)
            }
        }.value
    }

    /// A worker's link keeps the folder it was launched in: its lead stays bound after the move (TC#107).
    /// Only the launch folder itself is mapped, also across a second move; a link to another folder is not.
    static func recordWorkerRelocation(
        of tile: SessionID, from old: String, to fallback: String, links: CockpitWorkerLinks = .shared,
    ) {
        guard var link = links.links[tile] else { return }
        let launched = link.launchDirectory(of: old)
        guard link.worktree.map({ $0 == launched }) ?? true else { return }
        link.relocation = WorkerRelocation(from: launched, to: fallback)
        links.link(tile, link)
        CockpitOrchestrationLog.logger.notice(
            "worker \(tile.rawValue.uuidString, privacy: .public) moved out of its removed folder; link kept",
        )
    }

    func missingWorkingDirectoryNote(old: String, new: String) -> String {
        String(localized: "Arbeitsordner \(old) fehlt; fortgesetzt in \(new).", bundle: .main)
    }

    /// Moves a stopped tile with a missing folder to its fallback and persists that; otherwise, or when
    /// the tile changed meanwhile, returns it unchanged so the existing error stays visible.
    func adoptingFallbackWorkingDirectory(_ session: WorkspaceSession) async -> WorkspaceSession {
        guard let fallback = await fallbackWorkingDirectory(for: session),
              let current = workspaceSessions.first(where: { $0.id == session.id }),
              RuntimeSwitchSourceBinding(current) == RuntimeSwitchSourceBinding(session),
              runtimeStore.runtime(for: session.id)?.lifecycle.isRunning != true else { return session }
        let note = missingWorkingDirectoryNote(old: current.path, new: fallback)
        let adopted = current.continuing(inFallbackDirectory: fallback, note: note)
        _ = await carryClaudeTranscript(adopted, from: [current.path])
        // The copy awaited file work: a tile that changed or started meanwhile keeps its own state.
        guard let latest = workspaceSessions.first(where: { $0.id == session.id }),
              RuntimeSwitchSourceBinding(latest) == RuntimeSwitchSourceBinding(current),
              runtimeStore.runtime(for: session.id)?.lifecycle.isRunning != true else { return session }
        do {
            try await persistDirectoryRepair(adopted, previous: current)
        } catch {
            CockpitOrchestrationLog.logger.notice("Fallback working directory not persisted; takeover unchanged")
            return session
        }
        projectNotice = ProjectNotice(
            title: String(localized: "Arbeitsordner ersetzt", bundle: .main),
            message: note,
        )
        return adopted
    }

    /// Claude keeps a conversation under its folder's name (`ClaudeTranscriptStore`): a tile moved out of a
    /// removed folder takes it along, else it can neither resume nor hand over (TC#99). `former` are the
    /// folders the tile ran this conversation in; the original stays. Nil for a tile without Claude thread.
    func carryClaudeTranscript(
        _ session: WorkspaceSession, from former: [String],
    ) async -> ClaudeHandoffArchive.TranscriptAvailability? {
        guard session.isClaudeSession, let conversation = session.threadID.flatMap(UUID.init(uuidString:))
        else { return nil }
        let directory = URL(fileURLWithPath: session.path, isDirectory: true)
        let configuration = ClaudeAccountsController.shared.configurationDirectory(for: session.accountID)
        let folders = former.map { URL(fileURLWithPath: $0, isDirectory: true) }
        return await Task.detached(priority: .userInitiated) {
            ClaudeHandoffArchive.ensureTranscript(
                sessionID: conversation, workingDirectory: directory, configurationDirectory: configuration,
                formerWorkingDirectories: folders,
            )
        }.value
    }

    /// The same switch request for the moved tile; its thread reference follows the new folder.
    func relocatedForMissingDirectory(
        _ source: WorkspaceSession, request: PendingSessionHandoff,
    ) async throws -> (WorkspaceSession, PendingSessionHandoff) {
        let adopted = await adoptingFallbackWorkingDirectory(source)
        _ = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        guard adopted.path != source.path else { return (source, request) }
        var moved = PendingSessionHandoff(
            current: adopted, reference: request.reference?.relocated(to: adopted.path),
            targetAccounts: request.targetAccounts, sourceIsActive: request.sourceIsActive,
        )
        moved.claudeAccounts = request.claudeAccounts
        moved.originAccountID = request.originAccountID
        moved.deepSeekAccountIDs = request.deepSeekAccountIDs
        return (adopted, moved)
    }

    /// Opening a tile whose folder was removed resumes it in the fallback instead of only reporting it.
    func openFailedSession(_ session: WorkspaceSession, failure: WorkspaceRestorationFailure, manualOpen: Bool) {
        Task {
            let adopted = manualOpen && failure.recovery == .repairWorkingDirectory
                ? await adoptingFallbackWorkingDirectory(session) : session
            guard adopted.path != session.path else {
                projectNotice = ProjectNotice(
                    title: String(localized: "Session benötigt Recovery", bundle: .main),
                    message: failure.message,
                )
                return
            }
            await restore(adopted.awaitingRestoration(), focusAfterRestore: true, resumes: true)
        }
    }
}

extension ProjectSessionReference {
    func relocated(to path: String) -> Self {
        .init(
            threadID: threadID, account: account, title: title, lastTask: lastTask, status: status,
            model: model, modelProvider: modelProvider, branch: branch, workingDirectory: path,
            updatedAt: updatedAt, archived: archived, reachability: .available, reasoning: reasoning,
            permissions: permissions, memory: memory, sessionID: sessionID,
            forkedFromThreadID: forkedFromThreadID, parentThreadID: parentThreadID, source: source,
        )
    }
}
