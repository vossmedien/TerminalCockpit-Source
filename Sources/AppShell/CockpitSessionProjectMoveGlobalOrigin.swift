import CockpitInboxFeature
import CoreDomain
import Foundation
import ProjectFeature

@MainActor
enum CockpitSessionProjectMoveGlobalOrigin {
    static func requireNoPendingMove(_ worker: OrchestratorWorker, moves: [SessionProjectMoveReceipt]) throws {
        guard !moves.contains(where: {
            $0.request.move.source.sessionID.rawValue == worker.tile && [.moving, .unknown].contains($0.phase)
        }) else { throw SessionProjectMoveError.routingOwned }
    }

    static func require(
        _ worker: OrchestratorWorker, delegation: String, current: SessionProjectMoveBinding,
        launch: NativeInstructionReceipt, moves: [SessionProjectMoveReceipt],
    ) throws {
        guard worker.tile == current.sessionID.rawValue, let handoff = worker.handoff,
              handoff.intentID == "worker-handoff:" + delegation, launch.intentID == handoff.intentID,
              let plan = launch.launchPlan, plan.handoffID == handoff.intentID, plan.parentSessionID == nil,
              worker.worktree == plan.workingDirectory, worker.branch == plan.branch,
              worker.provider == plan.providerIdentifier, current.runtime.provider.rawValue == worker.provider,
              launch.target.sessionID == current.sessionID, launch.target.accountID == current.historyAccountID,
              launch.observedThreadID == current.threadID, launch.launchState == .bound,
              launch.nativeTurnID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false,
              [.accepted, .resultSubmitted, .verified].contains(launch.phase),
              let goal = handoff.goal, !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              CockpitRootView.nativeInstructionPayloadDigest(payloadIdentity: "worker-goal/v1", text: goal)
              == plan.requestedGoalDigest else { throw SessionProjectMoveError.routingOwned }
        let chain = try SessionProjectMoveChain(current: current, receipts: moves)
        try CockpitSessionProjectMoveAssignment.require(
            chain.receipts,
            launch: launch,
            digest: CockpitSessionProjectMoveAssignment.digest(worker, delegation: delegation),
        )
        _ = try chain.binding(projectID: launch.target.projectID, workingDirectory: plan.workingDirectory)
        guard chain.receipts.allSatisfy({ $0.proof?.goalCreatedAt != nil }),
              launch.goalObservation.map({ observation in
                  chain.receipts.first.map { $0.proof?.goalCreatedAt == observation.createdAt } ?? true
              }) ?? true else { throw SessionProjectMoveError.routingOwned }
    }
}

extension CockpitRootView {
    /// Informational reports retain their existing recipient and original payload. This adds no dispatch right.
    func requireGlobalWorkerMoveOrigin(_ worker: OrchestratorWorker, delegation: String) async throws {
        guard let tile = worker.tile else { return }
        let id = SessionID(rawValue: tile)
        try await CockpitSessionProjectMoveControl.loadProjection()
        let moves = try CockpitSessionProjectMoveControl.requireEvidence().receipts
            .filter { $0.request.move.source.sessionID == id }
        guard moves.contains(where: { [.moving, .moved, .unknown].contains($0.phase) }) else { return }
        let current = try await currentGlobalWorkerMoveBinding(id, provider: worker.provider)
        guard let intent = worker.handoff?.intentID,
              let launch = try await NativeInstructionJournal.shared.lookup(intent)?.receipt else {
            throw SessionProjectMoveError.routingOwned
        }
        try CockpitSessionProjectMoveGlobalOrigin.require(
            worker,
            delegation: delegation,
            current: current,
            launch: launch,
            moves: moves,
        )
        guard CockpitOrchestratorWorkers.all()[delegation] == worker
        else { throw SessionProjectMoveError.sourceChanged }
        guard try await currentGlobalWorkerMoveBinding(id, provider: worker.provider) == current else {
            throw SessionProjectMoveError.sourceChanged
        }
        try CockpitSessionProjectMoveGlobalOrigin.require(
            worker, delegation: delegation, current: current, launch: launch,
            moves: CockpitSessionProjectMoveControl.requireEvidence().receipts,
        )
    }

    private func currentGlobalWorkerMoveBinding(
        _ id: SessionID,
        provider: String,
    ) async throws -> SessionProjectMoveBinding {
        if let session = workspaceSessions.first(where: { $0.id == id }) {
            return try projectMoveBinding(session)
        }
        guard let reference = try await orchestration?.persistedProjectMoveSession(id),
              let thread = reference.threadID, let model = reference.model, let path = reference.workingDirectory else {
            throw SessionProjectMoveError.sourceChanged
        }
        return .init(
            sessionID: id, projectID: reference.projectID, historyAccountID: reference.effectiveHistoryAccountID,
            threadID: thread, workingDirectory: path,
            runtime: .init(
                provider: .init(rawValue: provider),
                accountID: reference.accountID,
                model: model,
                reasoningEffort: reference.reasoning,
            ),
            permissions: reference.permissions, memory: reference.memory,
        )
    }
}
