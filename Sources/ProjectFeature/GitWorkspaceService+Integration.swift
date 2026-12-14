import Foundation

public extension GitWorkspaceService {
    /// Called only from an explicit integration action. The caller also checks current ownership
    /// and active sessions; Git supplies its own index/ref locks. This is not an atomic multi-client transaction.
    /// Interrupted or changed output is never retried and is never followed by reset/abort/removal.
    func integrate(
        _ preview: GitIntegrationPreview,
        authorize: @Sendable (GitWorkspaceReview) async -> Bool,
    ) async throws -> GitIntegrationResult {
        let review = preview.review
        guard !preview.hasConflicts, !review.commits.isEmpty, review.source.isClean, review.target.isClean,
              review.target.branch != nil, review.source.directory.path != review.target.directory.path,
              await authorize(review) else { throw GitWorkspaceError.integrationNotAllowed }
        guard try await inspect(review.source.directory) == review.source,
              try await inspect(review.target.directory) == review.target else { throw GitWorkspaceError.staleReview }
        let inventory = try await worktrees(in: review.target.directory)
        guard let target = inventory.first(where: { $0.directory.path == review.target.directory.path }),
              target.lockedReason == nil, target.prunableReason == nil else {
            throw GitWorkspaceError.integrationNotAllowed
        }
        guard await authorize(review) else { throw GitWorkspaceError.integrationNotAllowed }
        let merged: GitCommandResult
        do {
            merged = try await command(
                review.target.directory,
                ["merge", "--no-edit", review.source.head],
                changesRepository: true,
            )
        } catch { throw GitWorkspaceError.integrationUnclear }
        guard merged.status == 0 else { throw GitWorkspaceError.integrationUnclear }
        return try await verifyIntegration(review)
    }
}

private extension GitWorkspaceService {
    func verifyIntegration(_ review: GitWorkspaceReview) async throws -> GitIntegrationResult {
        do {
            let target = try await inspect(review.target.directory)
            let source = try await inspect(review.source.directory)
            let sourceInTarget = try await command(
                target.directory,
                ["merge-base", "--is-ancestor", source.head, target.head],
            )
            let targetPreserved = try await command(target.directory, [
                "merge-base", "--is-ancestor", review.target.head, target.head,
            ])
            guard source == review.source, target.commonDirectory == review.target.commonDirectory,
                  target.branch == review.target.branch, target.isClean,
                  sourceInTarget.status == 0, targetPreserved.status == 0 else {
                throw GitWorkspaceError.integrationUnclear
            }
            return GitIntegrationResult(target: target, sourceHead: source.head)
        } catch { throw GitWorkspaceError.integrationUnclear }
    }
}
