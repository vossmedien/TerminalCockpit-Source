import CodexAPI
import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature
import TerminalAPI

struct CockpitSessionSleepEvidence: Sendable {
    let anchor: SessionSleepAnchor
    let observation: CodexCLIObservation
    let lease: NativeWorkReadLease
    let context: OrchestrationSessionContext
    let frontend: TerminalProcessIdentity
    let inputGeneration: UInt64
    let requestedAt: Date
}

extension CockpitRootView {
    func codexSleepEvidence(_ session: WorkspaceSession) async throws -> CockpitSessionSleepEvidence {
        guard !CockpitResourceComposition.shared.blocksPassiveRestore(session.id), !session.isClaudeSession,
              session.persistedReference != nil, let thread = session.threadID, let commands = sessionCommands,
              let runtime = runtimeStore.runtime(for: session.id), runtime.lifecycle.isRunning,
              let frontend = runtime.lifecycle.existingProcessIdentity,
              let generation = runtime.lifecycle.userInputGeneration,
              let context = orchestration?.currentContext(forSession: session.id) else {
            throw CockpitResourceControlError.sleepProtected
        }
        if let scheduling = automation?.scheduling {
            try await scheduling.refresh()
        }
        let requestedAt = Date()
        guard let lease = try await commands.nativeWorkReadLease(
            accountID: session.accountID, threadID: thread, sessionID: session.id,
        ), CockpitInactiveSessionDeactivator.leaseMatchesBackend(lease, session: session, backend: context.identity)
        else { throw CockpitResourceControlError.sleepProtected }
        let observation = try await commands.observeCLI(
            accountID: session.accountID,
            threadID: thread,
            nativeWorkLease: lease,
        )
        try await lease.validateBinding()
        guard let turn = observation.waiting?.endedTurnID,
              runtimeStore.runtime(for: session.id) === runtime, runtime.lifecycle.existingProcessIdentity == frontend,
              runtime.lifecycle.userInputGeneration == generation,
              orchestration?.currentContext(forSession: session.id) == context,
              workspaceSessions.contains(where: {
                  $0.projectID == session
                      .projectID && RuntimeSwitchSourceBinding($0) == RuntimeSwitchSourceBinding(session)
              }) else { throw CockpitResourceControlError.bindingChanged }
        let anchor = try codexSleepAnchor(
            session, observation: observation, runtimeIdentifier: lease.runtimeIdentifier, completedTurnID: turn,
        )
        return .init(
            anchor: anchor, observation: observation, lease: lease, context: context,
            frontend: frontend, inputGeneration: generation, requestedAt: requestedAt,
        )
    }

    private func codexSleepAnchor(
        _ session: WorkspaceSession, observation: CodexCLIObservation, runtimeIdentifier: String,
        completedTurnID: String,
    ) throws -> SessionSleepAnchor {
        guard let reference = session.persistedReference else { throw CockpitResourceControlError.bindingChanged }
        let goal = observation.goal.map(SessionSleepAnchor.Goal.init)
        let previous = CockpitResourceComposition.shared.sleeps[session.id]?.anchor
        let sameCompletion = previous?.matches(reference, provider: "codex") == true
            && previous?.runtimeIdentifier == runtimeIdentifier && previous?.completedTurnID == completedTurnID
            && previous?.goal == goal
        guard let anchor = SessionSleepAnchor(
            reference: reference, provider: "codex", runtimeIdentifier: runtimeIdentifier, goal: observation.goal,
            completedTurnID: completedTurnID,
            completedAt: sameCompletion ? previous?.completedAt ?? observation.capturedAt
                : observation.capturedAt,
        ) else { throw CockpitResourceControlError.sleepProtected }
        return anchor
    }

    func rememberSleepCompletion(_ evidence: CockpitSessionSleepEvidence, session: WorkspaceSession) async throws {
        guard SessionSleepEligibility.blocker(
            anchor: evidence.anchor, observation: evidence.observation,
            local: sleepProtection(session, holdingTypingLock: CockpitTypingLock.isHeld(session.id)),
            reason: .memoryPressure, requestedReadAt: evidence.requestedAt,
            ignoringWaitLoops: isBoundProjectLead(session),
        ) == nil else { throw CockpitResourceControlError.sleepProtected }
        let resources = CockpitResourceComposition.shared
        if resources.sleeps[session.id]?.anchor != evidence.anchor {
            try await resources.persistSleep(.init(anchor: evidence.anchor, reason: .inactivity, phase: .awake))
        }
    }
}
