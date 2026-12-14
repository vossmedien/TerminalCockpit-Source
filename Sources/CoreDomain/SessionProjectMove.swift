import Foundation

/// A project move changes only the project and directory of this exact existing session.
public struct SessionProjectMoveBinding: Codable, Equatable, Sendable {
    public let sessionID: SessionID
    public let projectID: ProjectID
    public let historyAccountID: AccountID
    public let threadID: String
    public let workingDirectory: String
    public let runtime: SessionRuntimeTarget
    public let permissions: SessionPermissionConfiguration
    public let memory: MemoryPackConfiguration

    public init(
        sessionID: SessionID, projectID: ProjectID, historyAccountID: AccountID, threadID: String,
        workingDirectory: String, runtime: SessionRuntimeTarget, permissions: SessionPermissionConfiguration,
        memory: MemoryPackConfiguration = .disabled,
    ) {
        self.sessionID = sessionID; self.projectID = projectID; self.historyAccountID = historyAccountID
        self.threadID = threadID; self.workingDirectory = workingDirectory
        self.runtime = runtime; self.permissions = permissions
        self.memory = memory
    }

    /// Location evidence does not override later settings approved through the existing native settings path.
    public func hasSameNativeLocation(as other: Self) -> Bool {
        sessionID == other.sessionID && projectID == other.projectID && historyAccountID == other.historyAccountID
            && threadID == other.threadID && workingDirectory == other.workingDirectory
            && runtime.accountID == other.runtime.accountID && runtime.provider == other.runtime.provider
    }
}

public struct SessionProjectMoveDestination: Codable, Equatable, Sendable {
    public let projectID: ProjectID
    public let projectPath: String
    public let workingDirectory: String

    public init(projectID: ProjectID, projectPath: String, workingDirectory: String) {
        self.projectID = projectID; self.projectPath = projectPath; self.workingDirectory = workingDirectory
    }
}

public struct SessionProjectMoveRequest: Codable, Equatable, Sendable, Identifiable {
    public let id: UUID
    public let source: SessionProjectMoveBinding
    public let destination: SessionProjectMoveDestination

    public init(id: UUID, source: SessionProjectMoveBinding, destination: SessionProjectMoveDestination) {
        self.id = id; self.source = source; self.destination = destination
    }

    /// Also called after decoding: Codable must not bypass the control boundary.
    public func validate() throws {
        guard !source.threadID.isEmpty, source.threadID.utf8.count <= 1024,
              !source.threadID.contains(where: { $0.isNewline || $0 == "\0" }),
              !source.runtime.model.isEmpty,
              [source.workingDirectory, destination.projectPath, destination.workingDirectory]
              .allSatisfy(Self.validPath), source.projectID != destination.projectID else {
            throw SessionProjectMoveError.invalidRequest
        }
    }

    private static func validPath(_ path: String) -> Bool {
        path.hasPrefix("/") && path.utf8.count <= 4096 && !path.contains { $0.isNewline || $0 == "\0" }
    }
}

public enum SessionProjectMoveError: String, Error, LocalizedError, Sendable {
    case invalidRequest = "INVALID_REQUEST"
    case sourceChanged = "SOURCE_CHANGED"
    case destinationChanged = "DESTINATION_CHANGED"
    case unsupportedProvider = "PROVIDER_PROJECT_MOVE_UNAVAILABLE"
    case busy = "SESSION_NOT_QUIESCENT"
    case pendingInput = "PENDING_INPUT"
    case routingOwned = "ROUTING_OWNERSHIP_REQUIRES_HANDOFF"
    case nativeUnconfirmed = "NATIVE_MOVE_UNCONFIRMED"
    case persistenceFailed = "PROJECT_MOVE_PERSISTENCE_FAILED"

    public var errorDescription: String? {
        switch self {
        case .invalidRequest: "Die Quell- oder Zielbindung ist ungültig."
        case .sourceChanged: "Die ursprüngliche Session hat sich geändert. Wähle sie erneut aus."
        case .destinationChanged: "Wähle ein registriertes Projekt und einen gültigen Ordner darin."
        case .unsupportedProvider: "Diese Laufzeit unterstützt den geprüften Projektwechsel noch nicht."
        case .busy: "Beende zuerst den laufenden Sessionprozess und warte auf seine vollständige Beendigung."
        case .pendingInput: "Kläre zuerst die offenen Fragen und ausstehenden Eingaben dieser Session."
        case .routingOwned: "Für diese Lead- oder Workerbindung fehlt noch die bestätigte Projektübergabe."
        case .nativeUnconfirmed: "Der native Arbeitsordner oder das bestehende Goal konnte nicht bestätigt werden."
        case .persistenceFailed: "Die neue Projektzuordnung konnte nicht gespeichert werden. Prüfe die Quittung."
        }
    }
}

/// Metadata-only proof; native history and Goal bodies never enter the control inbox.
public struct SessionProjectMoveProof: Codable, Equatable, Sendable {
    public let threadID: String
    public let workingDirectory: String
    public let runtimeIdentifier: String
    public let goalSHA256: String
    public let goalCreatedAt: Int64?
    public let goalTokensUsed: Int64?
    public let goalTimeUsedSeconds: Int64?
    /// Native Goal identity (thread + creation), independent of later status, text, budget or usage edits.
    public let goalIdentitySHA256: String?

    public init(
        threadID: String, workingDirectory: String, runtimeIdentifier: String, goalSHA256: String,
        goalCreatedAt: Int64?, goalTokensUsed: Int64?, goalTimeUsedSeconds: Int64?,
        goalIdentitySHA256: String? = nil,
    ) {
        self.threadID = threadID; self.workingDirectory = workingDirectory
        self.runtimeIdentifier = runtimeIdentifier; self.goalSHA256 = goalSHA256
        self.goalCreatedAt = goalCreatedAt; self.goalTokensUsed = goalTokensUsed
        self.goalTimeUsedSeconds = goalTimeUsedSeconds
        self.goalIdentitySHA256 = goalIdentitySHA256
    }

    public func preservesGoalProgress(since previous: Self) -> Bool {
        threadID == previous.threadID && goalIdentitySHA256 != nil
            && goalIdentitySHA256 == previous.goalIdentitySHA256 && goalCreatedAt == previous.goalCreatedAt
            && Self.nonDecreasing(previous.goalTokensUsed, goalTokensUsed)
            && Self.nonDecreasing(previous.goalTimeUsedSeconds, goalTimeUsedSeconds)
    }

    private static func nonDecreasing(_ before: Int64?, _ after: Int64?) -> Bool {
        switch (before, after) {
        case (nil, nil): true
        case let (before?, after?): after >= before
        default: false
        }
    }
}

public extension SessionProjectMoveRequest {
    var targetBinding: SessionProjectMoveBinding {
        .init(
            sessionID: source.sessionID, projectID: destination.projectID,
            historyAccountID: source.historyAccountID, threadID: source.threadID,
            workingDirectory: destination.workingDirectory, runtime: source.runtime,
            permissions: source.permissions, memory: source.memory,
        )
    }
}
