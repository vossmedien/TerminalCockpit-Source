import Foundation

public extension GitWorkspaceService {
    /// Git computes the actual merge tree without touching either index, branch or worktree.
    /// It may add unreachable tree/blob objects to the shared Git object store.
    func preview(_ review: GitWorkspaceReview) async throws -> GitIntegrationPreview {
        guard try await inspect(review.source.directory) == review.source,
              try await inspect(review.target.directory) == review.target else { throw GitWorkspaceError.staleReview }
        let result = try await command(review.target.directory, [
            "merge-tree", "--write-tree", "--name-only", "--no-messages", "-z",
            review.target.head, review.source.head,
        ], changesRepository: true)
        guard [0, 1].contains(result.status) else { throw failure(result) }
        let fields = try GitWorkspaceParsing.paths(result.stdout)
        guard let tree = fields.first, GitWorkspaceParsing.objectID(tree) else {
            throw GitExecutionError.incompleteOutput
        }
        let conflicts = Array(fields.dropFirst())
        guard result.status == 0 ? conflicts.isEmpty : !conflicts.isEmpty else {
            throw GitExecutionError.incompleteOutput
        }
        guard try await inspect(review.source.directory) == review.source,
              try await inspect(review.target.directory) == review.target else { throw GitWorkspaceError.staleReview }
        return GitIntegrationPreview(review: review, tree: tree, conflictingPaths: conflicts)
    }
}
