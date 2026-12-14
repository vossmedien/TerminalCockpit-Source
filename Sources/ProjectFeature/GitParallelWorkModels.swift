import Foundation

/// What one checkout changes against the line it branched from: uncommitted and untracked
/// files, plus its own commits when it is on a branch other than the main checkout's.
public struct CheckoutChanges: Equatable, Sendable {
    public let directory: String
    /// Shared by all worktrees of one repository.
    public let repository: String
    public let branch: String
    public let files: Set<String>

    public init(directory: String, repository: String, branch: String, files: Set<String>) {
        self.directory = directory
        self.repository = repository
        self.branch = branch
        self.files = files
    }
}

/// Two checkouts of one repository whose work meets: the same checkout, or the same files.
public struct ParallelWorkOverlap: Equatable, Sendable {
    public let first: CheckoutChanges
    public let second: CheckoutChanges
    public let files: [String]

    public init(first: CheckoutChanges, second: CheckoutChanges, files: [String]) {
        self.first = first
        self.second = second
        self.files = files
    }

    public var sharesCheckout: Bool {
        first.directory == second.directory
    }
}

/// What a worker's branch really contains, as evidence next to its own summary.
public struct BranchEvidence: Equatable, Sendable {
    public let branch: String
    public let base: String
    public let commits: [String]
    public let diffStat: String
    public let uncommitted: [String]

    public init(branch: String, base: String, commits: [String], diffStat: String, uncommitted: [String]) {
        self.branch = branch
        self.base = base
        self.commits = commits
        self.diffStat = diffStat
        self.uncommitted = uncommitted
    }

    public var isEmpty: Bool {
        commits.isEmpty && uncommitted.isEmpty
    }
}
