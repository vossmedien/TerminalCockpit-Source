import CoreDomain
import Foundation

extension CockpitRootView {
    /// Slash commands have no ordinary user-message receipt. Require an actual new native turn
    /// and the original goal active with unchanged objective/budget; transport bytes are insufficient.
    func modelCapacityAcceptance(_ receipt: NativeInstructionReceipt) async -> (threadID: String, turnID: String)? {
        guard let episode = matchingCapacityEpisode(receipt), let expected = episode.goal,
              let threadID = receipt.target.threadID, let since = receipt.sendingAt,
              let baseline = receipt.baselineTurnIDs, let commands = sessionCommands else { return nil }
        do {
            guard let turnID = try await commands.nativeTurnStartedAfter(
                accountID: receipt.target.accountID, threadID: threadID, since: since,
                excludingTurnIDs: baseline,
            ), let goal = try await commands.readThreadGoal(accountID: receipt.target.accountID, threadID: threadID),
            goal.state == .active, goal.objective == expected.objective, goal.tokenBudget == expected.tokenBudget,
            matchingCapacityEpisode(receipt) === episode else { return nil }
            return (threadID, turnID)
        } catch { return nil }
    }

    private func matchingCapacityEpisode(_ receipt: NativeInstructionReceipt) -> CockpitModelCapacityRecovery.Episode? {
        guard [.sending, .submitted, .unknown].contains(receipt.phase),
              let session = workspaceSessions.first(where: { $0.id == receipt.target.sessionID }),
              session.accountID == receipt.target.accountID, session.threadID == receipt.target.threadID,
              let episode = CockpitModelCapacityRecovery.shared.episodes[session.id],
              episode.intentID == receipt.intentID,
              CockpitModelCapacityRecovery.command(for: episode.goal) == "/goal resume",
              let lifecycle = runtimeStore.runtime(for: session.id)?.lifecycle, lifecycle.isRunning,
              CockpitModelCapacityRecovery.identity(session, lifecycle: lifecycle) == episode.identity,
              lifecycle.lastUserKeystroke.map({ $0 < (episode.policy.observedAt ?? .distantPast) }) ?? true,
              !hasLaterCapacitySessionInput(receipt) else { return nil }
        return episode
    }

    /// Another submitted instruction could account for the new turn; never attribute it to /goal.
    private func hasLaterCapacitySessionInput(_ receipt: NativeInstructionReceipt) -> Bool {
        guard let since = receipt.sendingAt else { return true }
        return NativeInstructionJournal.shared.records.values.contains {
            let other = $0.receipt
            return other.intentID != receipt.intentID && other.target == receipt.target
                && other.sendingAt.map { $0 >= since } == true
        }
    }
}
