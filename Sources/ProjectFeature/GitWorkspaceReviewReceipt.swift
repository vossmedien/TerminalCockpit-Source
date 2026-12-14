import Foundation

/// A historical Git preview only: no Codex verdict, test result or integration authority.
public struct GitWorkspaceReviewReceipt: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let source: URL
    public let target: URL
    public let commonDirectory: String
    public let sourceHead: String
    public let targetHead: String
    public let sourceBranch: String?
    public let targetBranch: String?
    public let base: String
    public let tree: String
    public let sourceWasClean: Bool
    public let targetWasClean: Bool
    public let hadConflicts: Bool
    public let observedAt: Date

    public init(preview: GitIntegrationPreview) {
        let review = preview.review
        schemaVersion = 1
        source = review.source.directory
        target = review.target.directory
        commonDirectory = review.source.commonDirectory
        sourceHead = review.source.head
        targetHead = review.target.head
        sourceBranch = review.source.branch
        targetBranch = review.target.branch
        base = review.base
        tree = preview.tree
        sourceWasClean = review.source.isClean
        targetWasClean = review.target.isClean
        hadConflicts = preview.hasConflicts
        observedAt = review.observedAt
    }

    public func validated() throws -> Self {
        guard schemaVersion == 1, source.isFileURL, target.isFileURL,
              source.path.hasPrefix("/"), target.path.hasPrefix("/"), commonDirectory.hasPrefix("/"),
              observedAt.timeIntervalSince1970.isFinite,
              [sourceHead, targetHead, base, tree].allSatisfy(GitWorkspaceParsing.objectID),
              Set([sourceHead, targetHead, base, tree].map(\.count)).count == 1
        else { throw GitWorkspaceReviewReceiptError.invalidReceipt }
        return self
    }

    /// Compare only with a newly observed preview; never restore a preview from this receipt.
    public func matchesGitPreview(_ preview: GitIntegrationPreview) -> Bool {
        let current = Self(preview: preview)
        return sourceWasClean && targetWasClean && !hadConflicts
            && current.sourceWasClean && current.targetWasClean && !current.hadConflicts
            && source == current.source && target == current.target
            && commonDirectory == current.commonDirectory
            && sourceHead == current.sourceHead && targetHead == current.targetHead
            && sourceBranch == current.sourceBranch && targetBranch == current.targetBranch
            && base == current.base && tree == current.tree
    }
}

public enum GitWorkspaceReviewReceiptError: Error, LocalizedError, Sendable {
    case invalidReceipt, unreadableStore, busyStore, newerObservation

    public var errorDescription: String? {
        switch self {
        case .invalidReceipt: "Gespeicherter Git-Prüfstand ist ungültig."
        case .unreadableStore: "Gespeicherter Git-Prüfstand ist nicht lesbar."
        case .busyStore: "Git-Prüfstand wird gerade von einem anderen Fenster gespeichert."
        case .newerObservation: "Ein neuerer Git-Prüfstand ist bereits gespeichert. Bitte die Vorschau aktualisieren."
        }
    }
}

/// Informational local preferences. Loading or saving never invokes Git or authorizes mutation.
public protocol GitWorkspaceReviewReceiptPersistence: Sendable {
    func latest(source: URL, target: URL) async throws -> GitWorkspaceReviewReceipt?
    /// Successful return means the observation was stored. An older observation throws.
    func save(_ receipt: GitWorkspaceReviewReceipt) async throws
}
