import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

extension CockpitRootView {
    func projectMoveBinding(_ session: WorkspaceSession) throws -> SessionProjectMoveBinding {
        guard let threadID = session.threadID, !threadID.isEmpty else { throw SessionProjectMoveError.sourceChanged }
        return .init(
            sessionID: session.id, projectID: session.projectID, historyAccountID: session.effectiveHistoryAccountID,
            threadID: threadID, workingDirectory: session.path,
            runtime: runtimeSwitchRequest(for: session).runtimeTarget,
            permissions: session.permissions, memory: session.memory,
        )
    }

    func validateSessionProjectMove(_ request: SessionProjectMoveControlRequest) async throws -> WorkspaceSession {
        try await CockpitSessionProjectMoveControl.loadProjection()
        let projects = projectController.projects
        try await Task.detached {
            try SessionProjectMoveDestinationValidation.validate(request.move.destination, projects: projects)
        }.value
        return try requireSessionProjectMove(request)
    }

    func requireSessionProjectMove(_ request: SessionProjectMoveControlRequest) throws -> WorkspaceSession {
        try request.validate()
        guard isPrimaryWindow, didBootstrapWorkspace,
              let session = workspaceSessions.first(where: { $0.id == request.move.source.sessionID }),
              try projectMoveBinding(session) == request.move.source,
              let reference = session.persistedReference else { throw SessionProjectMoveError.sourceChanged }
        _ = try reference.applyingProjectMove(request.move)
        guard projectController.projects.contains(where: {
            $0.id == request.move.destination.projectID && $0.kind == .project
                && $0.canonicalPath == request.move.destination.projectPath
        }) else { throw SessionProjectMoveError.destinationChanged }
        guard projectController.projects.contains(where: { $0.id == session.projectID && $0.kind == .project }) else {
            throw SessionProjectMoveError.sourceChanged
        }
        try requireProjectMoveDestinationUnowned(request.move)
        _ = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        // Moving a stopped tile never releases its session latch. Project/global STOP cannot be
        // escaped by relocating that tile into another project.
        try CockpitScopeStopLatch.shared.requireAllowed(session: nil, project: session.projectID)
        try CockpitScopeStopLatch.shared.requireAllowed(session: nil, project: request.move.destination.projectID)
        guard !CockpitScopeStopCenter.shared.blocksRestore(session: session.id, project: session.projectID),
              !CockpitScopeStopCenter.shared.blocksRestore(
                  session: session.id,
                  project: request.move.destination.projectID,
              ) else {
            throw CockpitScopeStopError.scopeStopped
        }
        try CockpitAccountWorkReserve.shared.requireWork(session.accountID)
        try requireProjectMoveCaller(request, target: session)
        try requireProjectMoveQuiescent(session)
        let routing = try sessionProjectMoveRoutingSnapshot(request)
        if let expected = CockpitSessionProjectMoveControl.routing[request.id], routing != expected {
            throw SessionProjectMoveError.sourceChanged
        }
        try orchestration?.requireSessionProjectMoveIdle(request.move)
        return session
    }

    private func requireProjectMoveCaller(
        _ request: SessionProjectMoveControlRequest, target: WorkspaceSession,
    ) throws {
        guard let caller = request.caller else { return } // Existing local operator boundary.
        if !caller.isManaged {
            guard ExternalAgentControlSetting.isOn else { throw SessionControlRefusal.externalNotAllowed }
            return
        }
        guard caller.sessionID == target.id.rawValue.uuidString.lowercased(),
              caller.accountID == target.accountID.rawValue.uuidString.lowercased(),
              caller.threadID == target.threadID, caller.cwd == target.path else {
            throw SessionControlRefusal.foreignTarget
        }
    }

    private func requireProjectMoveDestinationUnowned(_ request: SessionProjectMoveRequest) throws {
        let path = request.destination.workingDirectory
        guard !workspaceSessions.contains(where: {
            $0.id != request.source.sessionID && $0.path == path
                && runtimeStore.runtime(for: $0.id)?.lifecycle.isRunning == true
        }), !CockpitWorkerLinks.shared.links.contains(where: {
            $0.key != request.source.sessionID && $0.value.worktree == path && $0.value.accepted != true
        }), !CockpitOrchestratorWorkers.all().values.contains(where: {
            $0.tile != request.source.sessionID.rawValue && $0.worktree == path
        }) else { throw SessionProjectMoveError.routingOwned }
    }

    private func requireProjectMoveQuiescent(_ session: WorkspaceSession) throws {
        guard !session.isClaudeSession else { throw SessionProjectMoveError.unsupportedProvider }
        guard runtimeStore.runtime(for: session.id)?.lifecycle.isRunning != true,
              !CockpitRestoreInFlight.sessions.contains(session.id),
              CockpitSessionReopenControl.openingTargets[session.id] == nil else {
            throw SessionProjectMoveError.busy
        }
        guard !questionCenter.waitingSessionIDs.contains(session.id),
              !ClaudeActivityMonitor.shared.asksInProse(session.id),
              !questionCenter.all.contains(where: { $0.sessionID == session.id }),
              CockpitWorkerLinks.shared.queuedInputs[session.id]?.isEmpty != false,
              !CockpitWorkerLinks.shared.deliveringInputs.contains(session.id),
              !NativeInstructionJournal.shared.records.values.contains(where: {
                  $0.receipt.target.sessionID == session.id
                      && [.waiting, .sending, .submitted].contains($0.receipt.phase)
              }) else { throw SessionProjectMoveError.pendingInput }
        try CockpitSessionProjectMoveInputs.requireNoDraft(session.id)
        // Moving a lead or a parent with children would change a separate project authority.
        guard CockpitWorkerLinks.shared.workers(of: session.id).isEmpty,
              (orchestration?.state.settings.projectLeads ?? [])
              .contains(where: { $0.sessionID == session.id }) != true,
              (orchestration?.state.settings.projectLeadAssignments ?? []).contains(where: {
                  $0.provisioning?.sessionID == session.id
              }) != true else { throw SessionProjectMoveError.routingOwned }
    }
}

@MainActor
enum CockpitSessionProjectMoveInputs {
    static func requireNoDraft(_ session: SessionID) throws {
        guard !CockpitChatDraftStore.hasDraft(session: session)
        else { throw SessionProjectMoveError.pendingInput }
    }
}
