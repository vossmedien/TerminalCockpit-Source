import CockpitInboxFeature
import CoreDomain
import Foundation
import PersistenceAPI
import ProjectFeature

extension CockpitRootView {
    /// Executes admitted `cockpit_project_update` requests through the same catalog path the
    /// project sheet uses. The helper only owns durable admission and status reads.
    /// Returns whether unfinished work of its kind remains or could not be judged (`CockpitControlSlots`).
    @discardableResult
    func runProjectUpdateCycle() async -> Bool {
        guard isPrimaryWindow, didBootstrapWorkspace else { return true }
        let store = ProjectUpdateInbox(inbox: .standard)
        let receipts = await Task.detached(priority: .utility) { try? store.receipts() }.value ?? []
        for receipt in receipts {
            switch receipt.phase {
            case .updating:
                // An interrupted change is never replayed blindly; the user re-requests it.
                _ = await transitionProjectUpdate(receipt, to: .unknown, error: "UPDATE_INTERRUPTED", store: store)
            case .queued:
                await executeProjectUpdate(receipt, store: store)
            default:
                continue
            }
        }
        return receipts.contains { [.queued, .updating].contains($0.phase) }
    }

    private func executeProjectUpdate(_ receipt: ProjectUpdateReceipt, store: ProjectUpdateInbox) async {
        guard let updating = await transitionProjectUpdate(receipt, to: .updating, store: store) else { return }
        guard let project = projectController.projects.first(where: {
            $0.id.rawValue.uuidString.lowercased() == updating.request.projectID
        }) else {
            await finishProjectUpdate(updating, error: "PROJECT_NOT_FOUND", store: store)
            return
        }
        if let refusal = projectUpdateRefusal(updating.request) {
            await finishProjectUpdate(updating, error: refusal, store: store)
            return
        }
        do {
            try await applyProjectUpdate(updating, project: project, store: store)
        } catch {
            await finishProjectUpdate(updating, error: CockpitProjectUpdateAuthority.errorCode(error), store: store)
        }
    }

    private func projectUpdateRefusal(_ request: ProjectUpdateRequest) -> String? {
        CockpitProjectUpdateAuthority.refusal(
            request,
            sessions: workspaceSessions.map {
                .init(
                    id: $0.id.rawValue.uuidString,
                    projectID: $0.projectID.rawValue.uuidString,
                    isLead: isProjectLeadTile($0.id),
                )
            },
            externalControlOn: ExternalAgentControlSetting.isOn,
        )
    }

    private func applyProjectUpdate(
        _ updating: ProjectUpdateReceipt, project: PersistedProject, store: ProjectUpdateInbox,
    ) async throws {
        let request = updating.request
        // TC#309: the board-start pause and rules are app state of their own, set before any rename.
        if request.boardStartPaused != nil || request.boardStartRules != nil {
            try CockpitBoardStartSettings.shared.update(
                project.id, paused: request.boardStartPaused, rules: request.boardStartRules,
            )
        }
        guard request.changesCatalog else {
            _ = await transitionProjectUpdate(
                updating, to: .done, name: project.name, canonicalPath: project.canonicalPath, store: store,
            )
            return
        }
        let folder = updating.request.canonicalPath.map { URL(filePath: $0, directoryHint: .isDirectory) }
        let outcome = try await projectController.applyUpdate(
            project,
            name: updating.request.name ?? project.name,
            group: project.groupName,
            order: project.sortOrder,
            defaultPermissions: project.defaultPermissions,
            newFolder: folder,
        )
        CockpitOrchestrationLog.projectUpdated(
            id: updating.request.projectID,
            relocated: folder != nil,
            sessions: outcome.rewrittenSessionReferences,
            worktrees: outcome.rewrittenWorktrees,
        )
        _ = await transitionProjectUpdate(
            updating, to: .done, name: outcome.project.name,
            canonicalPath: outcome.project.canonicalPath,
            rewrittenSessionReferences: outcome.rewrittenSessionReferences,
            rewrittenWorktrees: outcome.rewrittenWorktrees, store: store,
        )
    }

    private func finishProjectUpdate(
        _ receipt: ProjectUpdateReceipt, error: String, store: ProjectUpdateInbox,
    ) async {
        _ = await transitionProjectUpdate(receipt, to: .failed, error: error, store: store)
    }

    private func transitionProjectUpdate(
        _ receipt: ProjectUpdateReceipt, to phase: ProjectUpdatePhase, name: String? = nil,
        canonicalPath: String? = nil, rewrittenSessionReferences: Int? = nil,
        rewrittenWorktrees: Int? = nil, error: String? = nil, store: ProjectUpdateInbox,
    ) async -> ProjectUpdateReceipt? {
        let updated = await Task.detached(priority: .utility) {
            try? store.transition(
                receipt, to: phase, name: name, canonicalPath: canonicalPath,
                rewrittenSessionReferences: rewrittenSessionReferences,
                rewrittenWorktrees: rewrittenWorktrees, error: error,
            )
        }.value
        if updated == nil {
            CockpitOrchestrationLog.logger.error("project-update receipt update failed")
        }
        return updated
    }
}
