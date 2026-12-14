import Foundation

/// Mac-owned route to an existing project lead, carried in the existing orchestrator envelope.
/// No heartbeat, project name or running PID can establish this route on the phone.
public struct CompanionProjectCoordinationSnapshot: Codable, Equatable, Sendable, Identifiable {
    public static let chatCapability = "projectChat/v1"
    public static let automaticChatCapability = "automaticProjectChat/v1"
    /// The offered request reaches an existing lead: unlike a first start, it takes several messages.
    public static let leadMessageCapability = "leadMessage/v1"
    public let projectID: UUID
    public let projectPath: String
    public let title: String
    public let observedAt: Date
    public var coordinator: CompanionSessionBinding?
    public var assignment: CompanionProjectLeadAssignmentSnapshot?
    public var reachability: String?
    public var waitReason: String?
    public var activeWork: String?
    public var model: String?
    public var reasoning: String?
    public var supportedCommands: [String]?
    public var contacts: [CompanionCoordinationContact]?
    public var workPackages: [CompanionWorkPackageSnapshot]?
    public var diagnostics: [CompanionDiagnosticSnapshot]?
    public var schedules: [CompanionScheduleSnapshot]?

    public init(projectID: UUID, projectPath: String, title: String, observedAt: Date) {
        self.projectID = projectID
        self.projectPath = projectPath
        self.title = title
        self.observedAt = observedAt
    }

    public var id: UUID {
        projectID
    }

    /// A dormant project opens a draft; only this explicitly advertised host port may receive its first request.
    public func chatRequest(now: Date = Date()) -> CompanionProjectChatRequest? {
        guard coordinator == nil, reachability == "dormant", let assignment,
              assignment.state == "dormant", assignment.originalRequestID == nil, assignment.isCurrent(now: now),
              let id = assignment.assignmentID,
              supportedCommands?.contains(Self.automaticChatCapability) == true else { return nil }
        let request = CompanionProjectChatRequest(
            projectID: projectID, projectPath: projectPath, assignmentID: id, revision: assignment.revision,
            observedAt: assignment.observedAt, validUntil: assignment.validUntil,
        )
        return request.isCurrent(now: now) ? request : nil
    }

    public var takesLeadMessages: Bool {
        supportedCommands?.contains(Self.leadMessageCapability) == true
    }

    /// Missing/future reachability values fail closed. Host authorization is still required per effect.
    public func chatTarget(now: Date = Date()) -> CompanionSessionBinding? {
        guard assignment.map({ $0.state == "bound" && $0.isCurrent(now: now) }) ?? true,
              reachability == "reachable", let coordinator, coordinator.isCurrent(now: now),
              coordinator.leadBindingID != nil, supportedCommands?.contains(Self.chatCapability) == true,
              coordinator.projectID == projectID, coordinator.projectPath == projectPath else { return nil }
        return coordinator
    }
}

/// One concrete contact; the host supplies its identity, cause, context and actual receipt facts.
public struct CompanionCoordinationContact: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let requestID: UUID
    public let sourceSessionID: UUID?
    public let target: CompanionSessionBinding
    public let cause: String
    public let createdAt: Date
    public var sender: String?
    public var route: String?
    public var contextPreview: String?
    public var jevDecision: String?
    public var jevEligibility: String?
    public var jevEffect: String?
    public var globalEscalation: String?
    public var receipt: CompanionCommandReceipt?
    public var answer: String?

    public init(
        id: String, requestID: UUID, sourceSessionID: UUID?, target: CompanionSessionBinding,
        cause: String, createdAt: Date,
    ) {
        self.id = id
        self.requestID = requestID
        self.sourceSessionID = sourceSessionID
        self.target = target
        self.cause = cause
        self.createdAt = createdAt
    }
}

/// Existing package/ownership projection, not a mobile task store or a hard file lock.
public struct CompanionWorkPackageSnapshot: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let revision: String
    public let title: String
    public let phase: String
    public var parent: CompanionSessionBinding?
    public var workers: [CompanionSessionBinding]?
    public var openChildIDs: [String]?
    public var nextOwner: CompanionSessionBinding?
    public var nextAction: String?
    public var worktree: String?
    public var branch: String?
    public var ownedPaths: [String]?
    public var conflicts: [String]?
    public var integratedRevision: String?
    public var remoteRevision: String?
    public var deliveredRevision: String?
    public var evidenceReference: String?

    public init(id: String, revision: String, title: String, phase: String) {
        self.id = id
        self.revision = revision
        self.title = title
        self.phase = phase
    }
}

/// A read and, when present, an actual repair reread from the existing host diagnostic path.
public struct CompanionDiagnosticSnapshot: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let source: String
    public let observedAt: Date
    public let target: CompanionSessionBinding
    public let finding: String
    public let nextAction: String
    public var repairRequestID: UUID?
    public var rereadAt: Date?
    public var rereadResult: String?
    public var repairCapability: String?

    public init(
        id: String, source: String, observedAt: Date, target: CompanionSessionBinding,
        finding: String, nextAction: String,
    ) {
        self.id = id
        self.source = source
        self.observedAt = observedAt
        self.target = target
        self.finding = finding
        self.nextAction = nextAction
    }
}
