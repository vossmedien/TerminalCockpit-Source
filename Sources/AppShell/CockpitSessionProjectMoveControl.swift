import CockpitInboxFeature
import CoreDomain
import Foundation
import OrchestrationFeature
import PersistenceAPI
import ProjectFeature

@MainActor
enum CockpitSessionProjectMoveControl {
    static var generation: UInt64 = 0
    static var writes = 0
    static var unresolvedWrite = false
    static var projection: Projection?
    static var inFlight = Set<String>()
    static var routing: [String: CockpitSessionProjectMoveRoutingSnapshot] = [:]
}

extension CockpitRootView {
    func submitSessionProjectMove(_ move: SessionProjectMoveRequest) async throws -> SessionProjectMoveReceipt {
        let request = try SessionProjectMoveControlRequest(move: move)
        let inbox = SessionProjectMoveInbox(inbox: .standard)
        let admitted = try await Task.detached { try inbox.submit(request) }.value
        if admitted.phase == .queued {
            await executeSessionProjectMove(request, inbox: inbox)
        }
        return try await Task.detached { try inbox.status(id: request.id) }.value
    }

    /// Returns whether unfinished work of its kind remains or could not be judged (`CockpitControlSlots`).
    @discardableResult
    func runSessionProjectMoveControlCycle() async -> Bool {
        // A queued move re-binds a native thread; under the launch hold it stays queued.
        guard isPrimaryWindow, didBootstrapWorkspace, !recoveryDecisionGate.holdsAutomaticWork else { return true }
        let inbox = SessionProjectMoveInbox(inbox: .standard)
        do {
            try await CockpitSessionProjectMoveControl.loadProjection(in: inbox)
            let receipts = try CockpitSessionProjectMoveControl.requireEvidence().receipts
            for receipt in receipts {
                if receipt.phase == .moved, let intent = receipt.sourceHandoffIntentID {
                    _ = try await NativeInstructionJournal.shared.lookup(intent)
                }
                guard !CockpitSessionProjectMoveControl.inFlight.contains(receipt.request.id) else { continue }
                if receipt.phase == .moving {
                    _ = try await CockpitSessionProjectMoveControl.transition(
                        inbox,
                        id: receipt.request.id,
                        expected: .moving,
                        to: .unknown,
                        detail: "MOVE_INTERRUPTED: inspect native CWD and original binding; never replay.",
                    )
                } else if receipt.phase == .queued {
                    await executeSessionProjectMove(receipt.request, inbox: inbox)
                }
            }
            return receipts.contains { [.queued, .moving].contains($0.phase) }
        } catch {
            CockpitOrchestrationLog.logger.error("session-project-move receipt read/write failed")
            return true
        }
    }

    private func executeSessionProjectMove(
        _ request: SessionProjectMoveControlRequest, inbox: SessionProjectMoveInbox,
    ) async {
        guard CockpitSessionProjectMoveControl.inFlight.insert(request.id).inserted else { return }
        let stop = CockpitSessionProjectMoveStopFence.begin(request.move)
        let attempt = SessionProjectMoveAttempt()
        defer {
            CockpitSessionProjectMoveControl.inFlight.remove(request.id)
            CockpitSessionProjectMoveControl.routing[request.id] = nil
            CockpitSessionProjectMoveStopFence.end(request.move)
        }
        do {
            try await loadSessionProjectMoveRouting(request.move.source.sessionID)
            CockpitSessionProjectMoveControl.routing[request.id] = try sessionProjectMoveRoutingSnapshot(request)
            let original = try await validateSessionProjectMove(request)
            guard let reference = original.persistedReference, let orchestration else {
                throw SessionProjectMoveError.persistenceFailed
            }
            try await orchestration.prepareSessionProjectMove(request.move, expectedSource: reference)
            attempt.original = reference
            try await CockpitTypingLock.tryRunForExplicitRestore(original.id, project: original.projectID) {
                try await applySessionProjectMove(request, inbox: inbox, attempt: attempt, stop: stop)
            }
        } catch {
            await finishFailedSessionProjectMove(request, inbox: inbox, attempt: attempt, stop: stop, error: error)
        }
    }

    private func applySessionProjectMove(
        _ request: SessionProjectMoveControlRequest, inbox: SessionProjectMoveInbox,
        attempt: SessionProjectMoveAttempt, stop: CockpitSessionProjectMoveStopFence,
    ) async throws {
        let permit = try CockpitGlobalStopPolicy.shared.requireWorkAllowed()
        let globalStop = CockpitGlobalStopPolicy.shared.storageAuthorization(permit)
        let authorizeStorage: @Sendable () throws -> Void = {
            try globalStop()
            try stop.requireCurrent()
        }
        let original = try await validateSessionProjectMove(request)
        attempt.configuration = try await sessionCommands?.nativeRemoteSessionConfiguration(
            accountID: original.accountID, threadID: request.move.source.threadID, memory: original.memory,
        )
        _ = try await validateSessionProjectMove(request)
        let proof = try await moveNativeSessionProject(
            request,
            inbox: inbox,
            attempt: attempt,
            stop: stop,
            permit: permit,
        )
        attempt.proof = proof
        _ = try await validateSessionProjectMove(request)
        try await persistSessionProjectMove(request.move, proof: proof, authorize: authorizeStorage) {
            _ = try await validateSessionProjectMove(request)
        }
        _ = try await CockpitSessionProjectMoveControl.transition(
            inbox,
            id: request.id,
            expected: .moving,
            to: .moved,
            proof: proof,
        )
        scheduleSessionInsight()
    }

    private func moveNativeSessionProject(
        _ request: SessionProjectMoveControlRequest, inbox: SessionProjectMoveInbox,
        attempt: SessionProjectMoveAttempt, stop: CockpitSessionProjectMoveStopFence, permit: CockpitGlobalStopPermit,
    ) async throws -> SessionProjectMoveProof {
        guard let mover = orchestrationConnector as? any SessionProjectMoveRuntime else {
            throw SessionProjectMoveError.unsupportedProvider
        }
        let prior = try SessionProjectMoveChain(
            current: request.move.source,
            receipts: CockpitSessionProjectMoveControl.requireEvidence().receipts,
        ).receipts.last?
            .proof
        let routing = CockpitSessionProjectMoveControl.routing[request.id]
        _ = try await CockpitSessionProjectMoveControl.transition(
            inbox,
            id: request.id,
            expected: .queued,
            to: .moving,
            sourceLaunchReceiptID: routing?.launch?.receiptID,
            sourceAssignmentSHA256: routing?.assignmentSHA256,
            sourceHandoffIntentID: routing?.launch?.intentID,
        )
        return try await mover.moveSessionProject(
            request.move, backendConfiguration: attempt.configuration, previousProof: prior,
            expectedGoalCreatedAt: routing?.launch?.goalObservation?.createdAt ?? prior?.goalCreatedAt,
            requiresExistingGoal: routing?.launch != nil,
            authorize: {
                try stop.requireCurrent()
                _ = try await validateSessionProjectMove(request)
                try await MainActor.run {
                    try stop.requireCurrent()
                    try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
                    _ = try requireSessionProjectMove(request)
                }
            },
        )
    }

    private func finishFailedSessionProjectMove(
        _ request: SessionProjectMoveControlRequest, inbox: SessionProjectMoveInbox,
        attempt: SessionProjectMoveAttempt, stop: CockpitSessionProjectMoveStopFence, error: any Error,
    ) async {
        guard let receipt = try? await Task.detached(operation: { try inbox.status(id: request.id) }).value,
              [.queued, .moving].contains(receipt.phase) else { return }
        if let restored = await recoverSessionProjectMove(request, attempt: attempt, stop: stop, error: error) {
            _ = try? await CockpitSessionProjectMoveControl.transition(
                inbox,
                id: request.id,
                expected: .moving,
                to: .refused,
                proof: restored,
                detail: "MOVE_ROLLED_BACK: original native CWD/Goal and persisted source confirmed.",
            )
            return
        }
        let notStarted = error as? SessionProjectMoveNotStarted
        _ = try? await CockpitSessionProjectMoveControl.transition(
            inbox,
            id: request.id,
            expected: receipt.phase,
            to: receipt
                .phase == .queued || notStarted != nil ? .refused :
                .unknown,
            detail: notStarted?
                .cause ?? (error as? SessionProjectMoveError)?
                .rawValue ?? String(reflecting: type(of: error)),
        )
    }

    private func recoverSessionProjectMove(
        _ request: SessionProjectMoveControlRequest, attempt: SessionProjectMoveAttempt,
        stop: CockpitSessionProjectMoveStopFence, error: any Error,
    ) async -> SessionProjectMoveProof? {
        guard let original = attempt.original, let orchestration,
              await (try? orchestration.projectMoveSourceIsUnchanged(original)) == true else { return nil }
        if let restored = error as? SessionProjectMoveSourceRestored,
           restored.proof.threadID == request.move.source.threadID,
           restored.proof.workingDirectory == request.move.source.workingDirectory {
            return restored.proof
        }
        guard let proof = attempt.proof,
              let mover = orchestrationConnector as? any SessionProjectMoveRuntime else { return nil }
        return try? await mover.restoreProjectMoveSource(
            request.move, proof: proof, backendConfiguration: attempt.configuration,
            authorize: {
                try stop.requireCurrent()
                _ = try await validateSessionProjectMove(request)
                try stop.requireCurrent()
            },
        )
    }
}

@MainActor
final class SessionProjectMoveAttempt {
    var original: PersistedSessionReference?
    var configuration: Data?
    var proof: SessionProjectMoveProof?
}
