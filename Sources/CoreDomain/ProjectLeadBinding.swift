import Foundation

/// An explicitly selected existing native project parent; never a second agent runtime.
public struct ProjectLeadBinding: Codable, Equatable, Sendable, Identifiable {
    public static let instructionScope = "project-lead"
    /// Subsequent user messages are not the one-time lead provisioning request.  They therefore
    /// need an independently renewable authorization path after the original session is bound.
    public static let userInstructionScope = "project-lead-user-input"
    public let id: UUID
    public let projectID: ProjectID
    public let sessionID: SessionID
    public let accountID: AccountID
    public let historyAccountID: AccountID
    public let threadID: String

    public init(
        id: UUID = UUID(), projectID: ProjectID, sessionID: SessionID, accountID: AccountID,
        historyAccountID: AccountID, threadID: String,
    ) {
        self.id = id
        self.projectID = projectID
        self.sessionID = sessionID
        self.accountID = accountID
        self.historyAccountID = historyAccountID
        self.threadID = threadID
    }

    /// The same lead after a proven account or provider move: its binding ID, project and tile stay,
    /// only account, history and thread follow the move.
    public func isSameLead(as other: ProjectLeadBinding?) -> Bool {
        guard let other else { return false }
        return id == other.id && projectID == other.projectID && sessionID == other.sessionID
    }

    public func owns(_ target: NativeInstructionTarget) -> Bool {
        target.projectID == projectID && target.sessionID == sessionID
            && target.accountID == accountID && target.threadID == threadID
    }
}
