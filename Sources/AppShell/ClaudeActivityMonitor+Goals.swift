import ClaudeCLIAdapter
import CockpitInboxFeature
import CoreDomain
import Foundation

extension ClaudeActivityMonitor {
    struct GoalObservation: Equatable {
        let binding: ReadBinding
        let objective: String?
        let status: SessionGoalSnapshot.State
    }

    func publishGoals(_ reads: [(Target, ClaudeTranscript)], now: Date) {
        let observations = reads.reduce(into: [SessionID: GoalObservation]()) { result, read in
            let (target, transcript) = read
            let state = Self.goalState(transcript)
            result[target.sessionID] = .init(
                binding: target.binding,
                objective: transcript.goalCondition
                    ?? transcript.achievedGoal,
                status: state,
            )
        }
        goalReadTimes = observations.mapValues { _ in now }
        if goalObservations != observations {
            goalObservations = observations
        }
    }

    func goalObservation(for session: WorkspaceSession) -> SessionGoalSnapshot? {
        guard let observation = goalObservations[session.id],
              observation.binding.transcriptID.uuidString.lowercased() == session.threadID?.lowercased(),
              observation.binding.directory.path == session.path,
              observation.binding.configurationDirectory == ClaudeAccountsController.shared
              .configurationDirectory(for: session.accountID),
              Date().timeIntervalSince(goalReadTimes[session.id] ?? .distantPast) < 90 else { return nil }
        return .init(state: observation.status, objective: observation.objective)
    }

    static func goalState(_ transcript: ClaudeTranscript) -> SessionGoalSnapshot.State {
        if transcript.isUsageLimited, transcript.hasActiveGoal || transcript.isGoalPaused {
            return .usageLimited
        }
        if transcript.isGoalPaused {
            return .paused
        }
        if transcript.hasActiveGoal {
            return .active
        }
        if transcript.achievedGoal != nil {
            return .complete
        }
        return transcript.hasGoalNotice || !transcript.isTailTruncated ? .absent : .unknown
    }
}

extension WorkspaceSession {
    func showingClaudeConversation(_ conversation: String) -> WorkspaceSession {
        WorkspaceSession(
            id: id, threadID: conversation, projectID: projectID, accountID: accountID,
            historyAccountID: historyAccountID, project: project,
            session: session, account: account, model: model, reasoning: reasoning, permissions: permissions,
            memory: memory, computerUsePolicy: computerUsePolicy, path: path, activity: activity,
            instructions: instructions, transcript: transcript, updatedAt: updatedAt,
            lastActivityAt: lastActivityAt, restoration: restoration, handoffOrigin: handoffOrigin,
            provider: .claude,
        )
    }
}
