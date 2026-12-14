import Foundation

public enum GitBranchIntegrationState: Equatable, Sendable {
    case includedByAncestry
    /// A squash may have included equivalent changes; this is not evidence of safe deletion.
    case notIncludedByAncestry
    case unknown
}

public extension GitParallelWork {
    static func overlaps(_ checkouts: [CheckoutChanges]) -> [ParallelWorkOverlap] {
        var result: [ParallelWorkOverlap] = []
        for (index, first) in checkouts.enumerated() {
            for second in checkouts[(index + 1)...] where second.repository == first.repository {
                let shared = first.files.intersection(second.files).sorted()
                if first.directory == second.directory || !shared.isEmpty {
                    result.append(.init(first: first, second: second, files: shared))
                }
            }
        }
        return result
    }

    static func integrationState(
        branch: String, into repository: URL, executor: any GitCommandExecuting,
    ) async -> GitBranchIntegrationState {
        let service = GitWorkspaceService(executor: executor)
        do {
            // Only the target's HEAD and branch matter; a full `inspect` also ran an untracked-files status
            // of the whole repository for every checked branch (1691: AhoiBrowser several times per second).
            let head = try await service.text(repository, ["rev-parse", "--verify", "HEAD"])
            let current = try await service.command(repository, ["symbolic-ref", "--quiet", "--short", "HEAD"])
            guard GitWorkspaceParsing.objectID(head), [0, 1].contains(current.status) else { return .unknown }
            let targetBranch = current.status == 0 ? try GitWorkspaceParsing.text(current.stdout) : nil
            let source = try await service.text(
                repository,
                ["rev-parse", "--verify", "--end-of-options", "\(branch)^{commit}"],
            )
            guard GitWorkspaceParsing.objectID(source), targetBranch != branch else { return .unknown }
            let included = try await service.command(repository, ["merge-base", "--is-ancestor", source, head])
            guard [0, 1].contains(included.status) else { return .unknown }
            return included.status == 0 ? .includedByAncestry : .notIncludedByAncestry
        } catch { return .unknown }
    }

    /// Legacy verdict remains conservative: branches without their own reflog progression
    /// are not reported merged. New review UI uses integrationState and never infers safe deletion.
    /// Nil when Git could not answer, so callers never cache a transient failure as "not merged".
    static func isMerged(
        branch: String, into repository: URL, executor: any GitCommandExecuting,
    ) async -> Bool? {
        switch await integrationState(branch: branch, into: repository, executor: executor) {
        case .includedByAncestry: break
        case .notIncludedByAncestry: return false
        case .unknown: return nil
        }
        let service = GitWorkspaceService(executor: executor)
        guard let reflog = try? await service.text(repository, ["reflog", "show", "--format=%H", branch]) else {
            return nil
        }
        return reflog.split(separator: "\n").count > 1
    }
}
