import CoreDomain
import Foundation

/// Stored orchestration state belongs to an exact tile, account, project and conversation.
/// Project names or a newly opened tile in the same folder cannot revive an old request.
enum OrchestrationCurrentSession {
    static func matches(_ identity: OrchestrationSessionIdentity, _ session: WorkspaceSession) -> Bool {
        guard identity.sessionID == session.id, identity.accountID == session.accountID,
              identity.projectID == session.projectID,
              let recorded = identity.threadID, let current = session.threadID
        else { return false }
        if recorded == current {
            return true
        }
        guard let recordedUUID = UUID(uuidString: recorded), let currentUUID = UUID(uuidString: current)
        else { return false }
        return recordedUUID == currentUUID
    }
}
