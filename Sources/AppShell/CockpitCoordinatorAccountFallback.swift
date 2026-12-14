import CoreDomain
import Foundation
import OrchestrationFeature
import SessionFeature

extension CockpitRootView {
    /// Only a Codex coordinator has a native Codex thread a fallback can transfer. A Claude or OpenCode
    /// coordinator keeps its own session ID there, which a Codex target cannot open (TC#151 review).
    static func coordinatorTransfersCodexThread(_ settings: OrchestrationSettings) -> Bool {
        (settings.modelStrategy.selection?.effectiveProvider ?? .codex) == .codex
    }

    /// The central coordinator is not a workspace tile. Move its native thread too, without
    /// discarding queued chat or replacing the conversation with a new-thread summary.
    /// `true` once a transfer was admitted and attempted; `false` when it was deferred or not due.
    @discardableResult
    func failOverCoordinator(_ policy: CockpitAccountExhaustionFallbackPolicy) async -> Bool {
        guard let permit = CockpitGlobalStopPolicy.shared.workPermit(),
              let orchestration,
              let sourceAccountID = orchestration.state.settings.orchestratorAccountID,
              policy.includesAllSessions == true ? sourceAccountID != policy.targetAccountID
              : sourceAccountID == policy.sourceAccountID,
              Self.coordinatorTransfersCodexThread(orchestration.state.settings),
              !orchestration.isAnsweringChat, !orchestration.isWaitingToAnswerChat
        else { return false }
        let wasRunning = !orchestration.isPaused
        guard await orchestration.beginCoordinatorTransfer() else { return false }
        logCoordinatorFallback(policy, source: sourceAccountID)
        defer { orchestration.endCoordinatorTransfer() }
        guard CockpitGlobalStopPolicy.shared.isCurrent(permit) else { return true }
        let threadID = orchestration.state.settings.orchestratorThreadID
        let currentModel = orchestration.state.settings.modelStrategy.selection
        let selection = policy.preservesModel == true ? nil : policy.selection
        do {
            try await transferCoordinatorForFallback(
                threadID: threadID, source: sourceAccountID, policy: policy, selection: selection, permit: permit,
            )
            try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
            try await orchestration.adoptTransferredCoordinator(
                from: sourceAccountID, to: policy.targetAccountID, threadID: threadID,
                model: (policy.preservesModel == true ? currentModel : nil)
                    ?? .init(model: policy.model, reasoningEffort: policy.reasoningEffort, provider: .codex),
                preserveModelStrategy: policy.preservesModel == true,
            )
        } catch {
            logCoordinatorFallback(policy, source: sourceAccountID, error: error)
            orchestration.reportConnectionError(error)
            return true
        }
        if wasRunning, CockpitGlobalStopPolicy.shared.isCurrent(permit) {
            await orchestration.resume()
        }
        return true
    }

    private func logCoordinatorFallback(
        _ policy: CockpitAccountExhaustionFallbackPolicy, source: AccountID, error: Error? = nil,
    ) {
        let sourceID = source.rawValue.uuidString
        let targetID = policy.targetAccountID.rawValue.uuidString
        let phase = error == nil ? "transfer pause acquired" : "transfer failed; paused"
        let errorType = error.map { String(reflecting: type(of: $0)) } ?? "none"
        let message = "coordinator fallback: \(phase) source \(sourceID) target \(targetID) type \(errorType)"
        CockpitOrchestrationLog.logger.notice("\(message, privacy: .public)")
    }

    private func transferCoordinatorForFallback(
        threadID: String?, source sourceAccountID: AccountID, policy: CockpitAccountExhaustionFallbackPolicy,
        selection: SessionModelSelection?, permit: CockpitGlobalStopPermit,
    ) async throws {
        guard let orchestration, let sessionCommands else { throw OrchestrationError.unavailable }
        if let threadID {
            await sessionCommands.bindThreadHistory(
                accountID: sourceAccountID, threadID: threadID,
                historyAccountID: orchestration.state.settings.orchestratorHistoryAccountID ?? sourceAccountID,
            )
            _ = try await sessionCommands.transferThread(
                threadID, from: sourceAccountID, to: policy.targetAccountID,
                turnPolicy: .interruptActiveTurn, modelSelection: selection,
                allowsNativeGoalRecreation: false,
                stopSource: {
                    guard let orchestrationConnector else { throw OrchestrationError.unavailable }
                    try await orchestrationConnector.closeCoordinator(accountID: sourceAccountID)
                },
                authorize: { try await MainActor.run {
                    try CockpitGlobalStopPolicy.shared.requireWorkAllowed(permit)
                } },
            )
        }
    }
}
