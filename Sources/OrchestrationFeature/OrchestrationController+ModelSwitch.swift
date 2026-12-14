import CoreDomain
import Foundation

public extension OrchestrationController {
    /// The model that answered last, if it answered since the last change of the coordinator.
    var lastCoordinatorCall: OrchestratorCallRecord? {
        state.calls?.last.flatMap { $0.date > coordinatorChangedAt ? $0 : nil }
    }

    func beginCoordinatorTransfer(
        afterCompletedChat: Bool = false, waitsForCurrentChat: Bool = false,
    ) async -> Bool {
        guard !isTransferringCoordinator,
              waitsForCurrentChat || afterCompletedChat || chatQueue.isIdleForTransfer
        else { return false }
        isTransferringCoordinator = true
        let controlRevision = controlGeneration
        // A manual configuration waits for the current reply, while the transfer fence keeps
        // subsequent requests queued. Pausing first could cancel that reply's native writer.
        if waitsForCurrentChat {
            await chatQueue.chatProcessingTask?.value
            guard !Task.isCancelled, controlGeneration == controlRevision else {
                endCoordinatorTransfer()
                return false
            }
        }
        await pause()
        return true
    }

    func endCoordinatorTransfer() {
        isTransferringCoordinator = false
        chatQueue.clearOutageNotice()
        if !chatQueue.queuedRequests.isEmpty {
            scheduleChatProcessing()
        }
    }

    /// A later explicit pause/settings change must not be undone by rejected preflight work.
    var coordinatorTransferRevision: Int? {
        isTransferringCoordinator ? controlGeneration : nil
    }

    /// Adopt a verified copy of the same native coordinator thread. Unlike a normal model
    /// change, this keeps its full conversation instead of starting from a journal summary.
    func adoptTransferredCoordinator(
        from sourceAccountID: AccountID, to targetAccountID: AccountID,
        threadID: String?, model: OrchestrationModelSelection, afterCompletedChat: Bool = false,
        preserveModelStrategy: Bool = false,
        permissions: SessionPermissionConfiguration? = nil,
    ) async throws {
        guard isPaused, afterCompletedChat || (!isAnsweringChat && !isWaitingToAnswerChat),
              state.settings.orchestratorAccountID == sourceAccountID,
              state.settings.orchestratorThreadID == threadID
        else { throw OrchestrationError.unavailable }
        let previous = state
        state.settings.orchestratorHistoryAccountID = threadID == nil ? nil
            : (previous.settings.orchestratorHistoryAccountID ?? sourceAccountID)
        state.settings.orchestratorAccountID = targetAccountID
        if let permissions {
            state.settings.coordinatorPermissions = permissions
        }
        state.settings.modelStrategy = preserveModelStrategy ? previous.settings.modelStrategy
            : .init(kind: .fixed, selection: model)
        state.settings.routineModel = preserveModelStrategy ? previous.settings.routineModel : model
        state.settings.policy.version += 1
        invalidatePendingDecisions()
        do { try await persist() } catch { restoreAfterFailedSave(previous); throw error }
        startsFreshCoordinator = false
        coordinatorChangedAt = Date()
        coordinatorFailures = 0
        escalatedDecisions.removeAll()
        startQuotaMonitoring()
    }

    /// Another model, provider, reasoning or account answers from now on.
    internal static func changesCoordinator(from old: OrchestrationSettings, to new: OrchestrationSettings) -> Bool {
        old.modelStrategy.selection != new.modelStrategy.selection
            || old.routineModel != new.routineModel
            || old.orchestratorAccountID != new.orchestratorAccountID
    }
}
