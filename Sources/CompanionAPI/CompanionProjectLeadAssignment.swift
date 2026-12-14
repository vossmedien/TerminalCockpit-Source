import Foundation

/// Host-owned assignment metadata. It reserves no phone-side runtime, account or native thread.
public struct CompanionProjectLeadAssignmentSnapshot: Codable, Equatable, Sendable {
    public let assignmentID: UUID?
    public let state: String
    public let revision: String
    public let observedAt: Date
    public let validUntil: Date
    public var originalRequestID: UUID?
    public var detail: String?

    public init(assignmentID: UUID?, state: String, revision: String, observedAt: Date, validUntil: Date) {
        self.assignmentID = assignmentID
        self.state = state
        self.revision = revision
        self.observedAt = observedAt
        self.validUntil = validUntil
    }

    public func isCurrent(now: Date = Date()) -> Bool {
        CompanionSessionBinding.validText(revision, maximum: 512) && observedAt.timeIntervalSince1970
            .isFinite && validUntil.timeIntervalSince1970.isFinite
            && observedAt <= now.addingTimeInterval(60) && validUntil > observedAt && now < validUntil
    }
}

/// The original first message targets a durable project assignment, before a native lead exists.
/// Root chooses and journals actual account/history/thread/F/B; the phone never invents those facts.
public struct CompanionProjectChatRequest: Codable, Equatable, Sendable {
    public let projectID: UUID
    public let projectPath: String
    public let assignmentID: UUID
    public let revision: String
    public let observedAt: Date
    public let validUntil: Date

    public init(
        projectID: UUID, projectPath: String, assignmentID: UUID, revision: String,
        observedAt: Date, validUntil: Date,
    ) {
        self.projectID = projectID
        self.projectPath = projectPath
        self.assignmentID = assignmentID
        self.revision = revision
        self.observedAt = observedAt
        self.validUntil = validUntil
    }

    public func isCurrent(now: Date = Date()) -> Bool {
        projectPath.hasPrefix("/") && CompanionSessionBinding.validText(projectPath, maximum: 4096)
            && CompanionSessionBinding.validText(revision, maximum: 512)
            && observedAt.timeIntervalSince1970.isFinite && validUntil.timeIntervalSince1970.isFinite
            && observedAt <= now.addingTimeInterval(60) && validUntil > observedAt && now < validUntil
    }

    /// Actual native facts arrive only from the authenticated host receipt, then remain immutable.
    public func contains(_ binding: CompanionSessionBinding) -> Bool {
        binding.isValid && binding.projectID == projectID && binding.projectPath == projectPath
            && binding.leadBindingID != nil
    }
}
