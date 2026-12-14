import CompanionAPI
import CoreDomain
import CryptoKit
import Foundation

extension CockpitRootView {
    /// Re-reads an already attached original Codex backend. This never creates, reconnects, or
    /// resumes a backend: missing F/B evidence leaves Companion controls unavailable.
    func originalCompanionBinding(matching expected: CompanionSessionBinding) async -> CompanionSessionBinding? {
        guard expected.isCurrent(),
              let session = workspaceSessions.first(where: {
                  $0.id.rawValue == expected.sessionID && $0.projectID.rawValue == expected.projectID
                      && $0.accountID.rawValue == expected.accountID
                      && $0.effectiveHistoryAccountID.rawValue == expected.historyAccountID
                      && $0.threadID == expected.threadID
              }) else { return nil }
        return await originalCompanionBinding(for: session, expectedLeadBindingID: expected.leadBindingID)
    }

    /// Captures F from the retained terminal frontend and B from SessionCommandCoordinator's
    /// existing-native-work lease. A snapshot validates the original backend before and after its
    /// read; the caller repeats this function at each asynchronous effect boundary.
    func originalCompanionBinding(
        for session: WorkspaceSession, expectedLeadBindingID: UUID? = nil,
    ) async -> CompanionSessionBinding? {
        await originalCompanionObservation(for: session, expectedLeadBindingID: expectedLeadBindingID)?.binding
    }

    /// Bound wire commands get no desktop fallback. Unsupported opcodes remain unavailable
    /// until their terminal delivery boundary can re-read this same original F/B lease.
    func executeOriginalBoundCompanionCommand(_ command: CompanionCommand) async -> CompanionCommandResult.Reason? {
        if command.action == .projectChat, command.projectRequest != nil {
            return await sendCompanionFirstProjectLeadMessage(command)
        }
        guard permitsCompanionCommandDuringLaunchHold(command), let binding = command.targetBinding,
              let execution = try? companionExecution(command) else {
            return .notPermitted
        }
        switch command.action {
        case .pauseBoundSession, .resumeBoundSession, .instructBoundSession:
            return await executeBoundCompanionSession(command, execution: execution) {
                await originalCompanionBinding(matching: binding)
            }
        case .projectChat:
            return await sendCompanionProjectLeadMessage(command, execution: execution) {
                await originalCompanionBinding(matching: binding)
            }
        case .changeSessionModel:
            return await changeModelFromCompanion(command, execution: execution)
        case .repairSession:
            return await repairCatalogFromCompanion(command, execution: execution)
        case .archiveWorkflowTask:
            return await archiveWorkflowTaskFromCompanion(command, execution: execution)
        default:
            return .notPermitted
        }
    }

    func originalCompanionFrontendMatches(_ session: WorkspaceSession, frontend: String) async -> Bool {
        let current = await nativeInstructionTarget(session)
        let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle
        return current.runtimeRevision == frontend
            && nativeTargetIsCurrent(session, lifecycle: lifecycle, pid: lifecycle?.processIdentifier)
            && workspaceSessions.first(where: { $0.id == session.id }).map {
                Self.sameCompanionInstructionBinding(session, $0)
            } == true
    }

    func companionBindingRevision(
        session: WorkspaceSession, frontend: String, backend: String, leadID: UUID?,
    ) -> String {
        let fields = [
            session.id.rawValue.uuidString,
            session.projectID.rawValue.uuidString,
            session.accountID.rawValue.uuidString,
            session.effectiveHistoryAccountID.rawValue.uuidString,
            session.threadID ?? "",
            session.path,
            frontend,
            backend,
            leadID?.uuidString ?? "",
        ]
        let data = Data(fields.joined(separator: "\u{0}").utf8)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

extension CockpitRootView {
    /// Publishes only a fresh observation of the retained original backend. A missing lease, an
    /// account/project/session replacement, a scope stop, or a backend reattachment removes it.
    func refreshCompanionBindingSnapshots(now: Date = Date()) async {
        let sessions = workspaceSessions
        let workAllowed = CockpitGlobalStopPolicy.shared.workPermit() != nil
        let projectPaths = Dictionary(
            projectController.listedProjects.map { ($0.id, $0.canonicalPath) },
            uniquingKeysWith: { first, _ in first },
        )
        await CockpitCompanionBindingSnapshots.shared.refresh(
            sessions: sessions,
            workAllowed: workAllowed,
            isEligible: { session in companionBindingPublicationAllowed(session) },
            projectPath: { projectPaths[$0.projectID] ?? "" },
            leadBindingID: { session in companionProjectLeadBindingID(session) },
            read: { session, leadBindingID in
                await originalCompanionObservation(for: session, expectedLeadBindingID: leadBindingID)
            },
            now: now,
        )
    }

    func companionPublishedBinding(for session: WorkspaceSession, now: Date = Date()) -> CompanionSessionBinding? {
        companionPublishedObservation(for: session, now: now)?.binding
    }

    func companionPublishedObservation(
        for session: WorkspaceSession, now: Date = Date(),
    ) -> CockpitCompanionBindingSnapshots.Observation? {
        guard let projectPath = projectController.listedProjects.first(where: { $0.id == session.projectID })?
            .canonicalPath else { return nil }
        return CockpitCompanionBindingSnapshots.shared.observation(
            for: session,
            workAllowed: CockpitGlobalStopPolicy.shared.workPermit() != nil,
            isEligible: { candidate in companionBindingPublicationAllowed(candidate) },
            projectPath: projectPath, leadBindingID: companionProjectLeadBindingID(session),
            now: now,
        )
    }

    func addingCompanionNativeWork(
        to snapshot: CompanionSessionSnapshot, session: WorkspaceSession, now: Date = Date(),
    ) -> CompanionSessionSnapshot {
        var result = snapshot
        let original = companionPublishedObservation(for: session, now: now)
        result.binding = original?.binding
        return result
    }

    private func companionBindingPublicationAllowed(_ session: WorkspaceSession) -> Bool {
        guard !session.isClaudeSession, session.threadID != nil,
              runtimeStore.runtime(for: session.id)?.lifecycle.isRunning == true,
              !CockpitScopeStopLatch.shared.blocks(session: session.id, project: session.projectID)
        else { return false }
        let projects = projectController.listedProjects
        // Resolved once per session: inside the project loop it cost projects² path resolutions per
        // session on every companion pass (main-thread hot path in the 1584 profile).
        let owner = CockpitWorktrees.project(containing: URL(fileURLWithPath: session.path), projects: projects)
        return owner?.id == session.projectID
            && projects.contains { $0.id == session.projectID && projectController.isReachable($0) }
    }

    func companionProjectLeadBindingID(_ session: WorkspaceSession) -> UUID? {
        guard let lead = orchestration?.projectLead(for: session.projectID), lead.sessionID == session.id,
              lead.accountID == session.accountID, lead.historyAccountID == session.effectiveHistoryAccountID,
              lead.threadID == session.threadID else { return nil }
        return lead.id
    }
}
