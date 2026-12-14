import CodexAPI
import CompanionAPI
import CoreDomain
import Foundation
import OrchestrationFeature
import TerminalAPI

extension CockpitRootView {
    /// The existing original read supplies both facts and binding. The current frontend/context
    /// predicate is only a publication veto; effects still re-read their native lease.
    func originalCompanionObservation(
        for session: WorkspaceSession, expectedLeadBindingID: UUID?,
    ) async -> CockpitCompanionBindingSnapshots.Observation? {
        guard !session.isClaudeSession, let threadID = session.threadID, let commands = sessionCommands,
              let project = projectController.listedProjects.first(where: {
                  $0.id == session.projectID && projectController.isReachable($0)
              }), CockpitWorktrees.project(
                  containing: URL(fileURLWithPath: session.path), projects: projectController.listedProjects,
              )?.id == project.id, let runtime = runtimeStore.runtime(for: session.id),
              let process = runtime.lifecycle.existingProcessIdentity else { return nil }
        let context = (
            runtime: runtime, process: process, controller: orchestration,
            backend: orchestration?.currentContext(forSession: session.id)?.identity,
        )
        let target = await nativeInstructionTarget(session)
        guard target.engineIdentifier == "codex", target.threadID == threadID,
              let frontend = target.runtimeRevision, !frontend.isEmpty else { return nil }
        do {
            guard let lease = try await commands.nativeWorkReadLease(
                accountID: session.accountID, threadID: threadID, sessionID: session.id,
            ), lease.sessionID == session.id, lease.accountID == session.accountID,
            lease.historyAccountID == session.effectiveHistoryAccountID, lease.threadID == threadID,
            !lease.runtimeIdentifier.isEmpty, let native = try await lease.snapshot() else { return nil }
            if let backend = context.backend,
               !CockpitInactiveSessionDeactivator.leaseMatchesBackend(lease, session: session, backend: backend) {
                return nil
            }
            guard await originalCompanionFrontendMatches(session, frontend: frontend) else { return nil }
            try await lease.validateBinding()
            guard native.isFresh(), companionOriginalSourceIsCurrent(session, context: context),
                  companionProjectLeadBindingID(session) == expectedLeadBindingID else { return nil }
            let binding = companionObservedBinding(
                session, projectPath: project.canonicalPath, frontend: frontend,
                backend: lease.runtimeIdentifier, leadID: expectedLeadBindingID,
            )
            return .init(binding: binding, nativeWork: native, isCurrent: {
                companionOriginalSourceIsCurrent(session, context: context)
                    && companionProjectLeadBindingID(session) == expectedLeadBindingID
            })
        } catch { return nil }
    }

    private func companionOriginalSourceIsCurrent(
        _ session: WorkspaceSession,
        context: (
            runtime: WorkspaceSessionRuntime,
            process: TerminalProcessIdentity,
            controller: OrchestrationController?,
            backend: OrchestrationSessionIdentity?,
        ),
    ) -> Bool {
        nativeTargetIsCurrent(session, lifecycle: context.runtime.lifecycle, pid: context.process.processIdentifier)
            && runtimeStore.runtime(for: session.id) === context.runtime
            && context.runtime.lifecycle.existingProcessIdentity == context.process
            && orchestration === context.controller
            && orchestration?.currentContext(forSession: session.id)?.identity == context.backend
            && context.controller?.projectLeadClosureRole(projectID: session.projectID, sessionID: session.id)
            != .unresolved
            && workspaceSessions.first(where: { $0.id == session.id }).map {
                Self.sameCompanionInstructionBinding(session, $0)
            } == true
    }

    private func companionObservedBinding(
        _ session: WorkspaceSession, projectPath: String, frontend: String, backend: String, leadID: UUID?,
    ) -> CompanionSessionBinding {
        let now = Date()
        return .init(
            projectID: session.projectID.rawValue, projectPath: projectPath,
            sessionID: session.id.rawValue, accountID: session.accountID.rawValue,
            historyAccountID: session.effectiveHistoryAccountID.rawValue, threadID: session.threadID ?? "",
            frontendGeneration: frontend, backendGeneration: backend,
            revision: companionBindingRevision(session: session, frontend: frontend, backend: backend, leadID: leadID),
            observedAt: now, validUntil: now.addingTimeInterval(CompanionMirrorLease.lifetime), leadBindingID: leadID,
        )
    }
}
