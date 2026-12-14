import CoreDomain
import Foundation

/// A pause belongs to one existing destination, never merely to its displayed name.
struct SessionGoalBinding: Codable, Equatable, Sendable {
    let sessionID: SessionID
    let accountID: AccountID
    let projectID: ProjectID
    let threadID: String?
    let path: String

    init(_ session: WorkspaceSession) {
        sessionID = session.id; accountID = session.accountID; projectID = session.projectID
        threadID = session.threadID; path = session.path
    }

    func matches(_ session: WorkspaceSession) -> Bool {
        self == Self(session)
    }
}
