import Foundation

/// A fixed helper account with either a snapshot-confirmed session or a declared external identity.
public struct OrchestratorMessageCaller: Codable, Equatable, Sendable {
    public static let externalPrefix = "external:"
    public let accountID: String
    public let sessionID: String
    public let threadID: String
    public let cwd: String
    /// External agents declare their identity; only managed source tuples are snapshot-confirmed.
    public var isManaged: Bool {
        UUID(uuidString: sessionID) != nil
    }

    /// The declared external agent ID, or nil for a managed or malformed caller.
    public var externalAgentID: String? {
        guard sessionID.hasPrefix(Self.externalPrefix) else { return nil }
        let agent = String(sessionID.dropFirst(Self.externalPrefix.count))
        return ExternalAgentIdentity.isValid(agent) ? agent : nil
    }

    /// The one rule for a declared external source thread: the app revalidates with it before delivery,
    /// and the helper refuses anything else at admission instead of answering `queued`.
    public static func isValidExternalThreadID(_ threadID: String) -> Bool {
        UUID(uuidString: threadID) != nil
    }

    public init(accountID: String, sessionID: String, threadID: String, cwd: String) {
        self.accountID = accountID.lowercased(); self.sessionID = sessionID.lowercased()
        self.threadID = threadID; self.cwd = cwd
    }
}
