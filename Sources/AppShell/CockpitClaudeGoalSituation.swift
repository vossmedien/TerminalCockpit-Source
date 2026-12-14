import ClaudeCLIAdapter
import Foundation
import SessionFeature

@MainActor
extension ClaudeStartGoal {
    static var shownInHead: Set<UUID> = []

    static func isShownInHead(
        _ goal: String, conversation: UUID, transcript: ClaudeTranscript?, head: @escaping @Sendable () -> String?,
    ) async -> Bool {
        guard carried.contains(conversation) else { return false }
        if shownInHead.contains(conversation) {
            return true
        }
        if transcript.map({ CockpitClaudeGoals.isShowing(goal, in: $0) }) == true {
            shownInHead.insert(conversation)
            return true
        }
        if told.contains(conversation) {
            return false
        }
        guard let condition = await Task.detached(priority: .utility, operation: head).value,
              CockpitClaudeGoals.isShowing(goal, condition: condition) else { return false }
        shownInHead.insert(conversation)
        return true
    }
}

extension CockpitRootView {
    /// Where the tile stands for the goal driver: its tail, its process's attempts, and for a process started
    /// with its goal, whether the transcript's head shows that goal set.
    func goalSituation(
        _ goal: String, session: WorkspaceSession, lifecycle: TerminalLifecycleController,
        transcript: ClaudeTranscript?,
    ) async -> ClaudeGoalSituation {
        let conversation = session.threadID.flatMap(UUID.init(uuidString:))
        let activeTool = transcript?.pendingToolUseAt.map {
            Date().timeIntervalSince($0) < ClaudeTranscript.toolCallLimit
        } ?? false
        var situation = ClaudeGoalSituation(
            goal: goal, transcript: transcript,
            attempt: conversation.flatMap {
                CockpitClaudeGoals.attempt(for: $0, process: lifecycle.processIdentifier)
            },
            working: ClaudeActivityMonitor.shared.working.contains(session.id)
                || transcript?.isActive() == true || activeTool,
            lastActivity: transcript?.lastActivity,
        )
        guard let conversation else { return situation }
        let directory = URL(fileURLWithPath: session.path)
        let configuration = ClaudeAccountsController.shared.configurationDirectory(for: session.accountID)
        situation.startGoalShown = await ClaudeStartGoal.isShownInHead(
            goal, conversation: conversation, transcript: transcript,
        ) {
            ClaudeTranscript.startGoalConditionExtended(
                sessionID: conversation, workingDirectory: directory, configurationDirectory: configuration,
            )
        }
        return situation
    }
}
