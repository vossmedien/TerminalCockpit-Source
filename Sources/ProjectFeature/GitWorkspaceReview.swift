import Foundation

public struct GitWorktreeDescriptor: Identifiable, Equatable, Sendable {
    public var id: String {
        directory.path
    }

    public let directory: URL
    public let head: String?
    public let branch: String?
    public let isBare: Bool
    public let lockedReason: String?
    public let prunableReason: String?

    public init(
        directory: URL, head: String?, branch: String?, isBare: Bool,
        lockedReason: String?, prunableReason: String?,
    ) {
        self.directory = directory
        self.head = head
        self.branch = branch
        self.isBare = isBare
        self.lockedReason = lockedReason
        self.prunableReason = prunableReason
    }
}

public struct GitCheckoutSnapshot: Equatable, Sendable {
    public let directory: URL
    public let commonDirectory: String
    public let head: String
    public let branch: String?
    public let status: Data
    public var isClean: Bool {
        status.isEmpty
    }

    public init(directory: URL, commonDirectory: String, head: String, branch: String?, status: Data) {
        self.directory = directory
        self.commonDirectory = commonDirectory
        self.head = head
        self.branch = branch
        self.status = status
    }
}

public struct GitWorkspaceReview: Sendable {
    public let source: GitCheckoutSnapshot
    public let target: GitCheckoutSnapshot
    public let base: String
    public let committedPaths: [String]
    public let sourceUncommittedPaths: [String]
    public let targetUncommittedPaths: [String]
    public let commits: [String]
    public let commitsTruncated: Bool
    public let observedAt: Date
}

public struct GitIntegrationPreview: Sendable {
    public let review: GitWorkspaceReview
    public let tree: String
    public let conflictingPaths: [String]
    public var hasConflicts: Bool {
        !conflictingPaths.isEmpty
    }
}

public struct GitIntegrationResult: Sendable {
    public let target: GitCheckoutSnapshot
    public let sourceHead: String
}

public enum GitWorkspaceError: Error, LocalizedError {
    case differentRepository
    case staleReview
    case invalidPath
    case untrackedFile
    case integrationNotAllowed
    case integrationUnclear

    public var errorDescription: String? {
        switch self {
        case .differentRepository: "Die Arbeitsbäume gehören nicht zum selben Repository."
        case .staleReview: "Der Arbeitsstand hat sich geändert. Bitte die Vorschau aktualisieren."
        case .invalidPath: "Der Dateipfad gehört nicht zu diesem Review."
        case .untrackedFile: "Die Datei ist noch nicht in Git erfasst; es gibt keinen Git-Diff."
        case .integrationNotAllowed: "Integration ist für diesen Arbeitsstand nicht freigegeben."
        case .integrationUnclear:
            "Der Integrationsausgang ist unklar. Arbeitsbaum prüfen; nicht automatisch wiederholen."
        }
    }
}
