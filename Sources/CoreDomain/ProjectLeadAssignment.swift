import Foundation

/// A permanent project responsibility, without creating a runtime for a dormant project.
public struct ProjectLeadAssignment: Codable, Equatable, Sendable, Identifiable {
    public static let instructionScope = "project-lead-provisioning"

    public struct Provisioning: Codable, Equatable, Sendable {
        public let requestID: UUID
        public let sessionID: SessionID

        public init(requestID: UUID, sessionID: SessionID) {
            self.requestID = requestID
            self.sessionID = sessionID
        }
    }

    public let id: UUID
    public let projectID: ProjectID
    /// Stored before launch. An unresolved attempt retains this SID instead of launching another.
    public let provisioning: Provisioning?

    /// Lets the original launch intent reserve its target before claiming; dormant entries create no tile.
    public var provisioningSessionID: SessionID {
        SessionID(rawValue: id)
    }

    public init(id: UUID = UUID(), projectID: ProjectID, provisioning: Provisioning? = nil) {
        self.id = id
        self.projectID = projectID
        self.provisioning = provisioning
    }
}
