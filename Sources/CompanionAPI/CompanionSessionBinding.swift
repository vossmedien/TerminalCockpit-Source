import Foundation

/// Observed host identity, never an access grant. Generations belong to separate native lifecycles.
public struct CompanionSessionBinding: Codable, Equatable, Sendable {
    public let projectID: UUID
    public let projectPath: String
    public let sessionID: UUID
    public let accountID: UUID
    public let historyAccountID: UUID
    public let threadID: String
    public let frontendGeneration: String
    public let backendGeneration: String
    public let revision: String
    public let observedAt: Date
    public let validUntil: Date
    /// The stored project-lead slot; a new selection invalidates pending inputs to the previous slot.
    public let leadBindingID: UUID?

    public init(
        projectID: UUID, projectPath: String, sessionID: UUID, accountID: UUID, historyAccountID: UUID,
        threadID: String, frontendGeneration: String, backendGeneration: String, revision: String,
        observedAt: Date, validUntil: Date,
        leadBindingID: UUID? = nil,
    ) {
        self.projectID = projectID
        self.projectPath = projectPath
        self.sessionID = sessionID
        self.accountID = accountID
        self.historyAccountID = historyAccountID
        self.threadID = threadID
        self.frontendGeneration = frontendGeneration
        self.backendGeneration = backendGeneration
        self.revision = revision
        self.observedAt = observedAt
        self.validUntil = validUntil
        self.leadBindingID = leadBindingID
    }

    public var isValid: Bool {
        projectPath.hasPrefix("/") && Self.validText(projectPath, maximum: 4096)
            && [threadID, frontendGeneration, backendGeneration, revision].allSatisfy {
                Self.validText($0, maximum: 512)
            }
            && observedAt.timeIntervalSince1970.isFinite && validUntil.timeIntervalSince1970.isFinite
            && validUntil > observedAt
    }

    public func isCurrent(now: Date = Date()) -> Bool {
        isValid && observedAt <= now.addingTimeInterval(60) && now < validUntil
    }

    /// Identity/revision equality is additional to fresh channel, STOP, reserve and effect authorization.
    public func matches(_ current: Self, now: Date = Date()) -> Bool {
        isCurrent(now: now) && current.isCurrent(now: now)
            && projectID == current.projectID && projectPath == current.projectPath
            && sessionID == current.sessionID && accountID == current.accountID
            && historyAccountID == current.historyAccountID && threadID == current.threadID
            && frontendGeneration == current.frontendGeneration && backendGeneration == current.backendGeneration
            && revision == current.revision
            && leadBindingID == current.leadBindingID
    }

    static func validText(_ text: String, maximum: Int) -> Bool {
        !text.isEmpty && text.utf8.count <= maximum
            && text == text.trimmingCharacters(in: .whitespacesAndNewlines)
            && !text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
}

/// Native facts from the same observed revision; missing coverage remains unknown.
public struct CompanionNativeWorkSnapshot: Codable, Equatable, Sendable {
    /// Unchanged facts reach the phone with the aged track: up to 45 s read, 60 s pass and 75 s refresh.
    public static let currentFor: TimeInterval = 180

    public var source: String
    public var observedAt: Date
    public var revision: String
    public var goalID: String?
    public var goalCreatedAt: Date?
    public var goalStatus: String?
    public var goalObjective: String?
    public var goalWasRead: Bool?
    public var turnID: String?
    public var turnStatus: String?
    public var childIDs: [String]?
    public var backgroundIDs: [String]?
    public var childrenComplete: Bool?
    public var backgroundComplete: Bool?

    public init(source: String, observedAt: Date, revision: String) {
        self.source = source
        self.observedAt = observedAt
        self.revision = revision
    }
}

/// How long the Mac promises a published binding or lead assignment. Longer than CloudKit's longest
/// pause in the mirror (five minutes): with 60 s, every refused write took the iPhone's send button
/// away. A promise grants nothing: every effect reads the original again.
public enum CompanionMirrorLease {
    public static let lifetime: TimeInterval = 10 * 60
}
