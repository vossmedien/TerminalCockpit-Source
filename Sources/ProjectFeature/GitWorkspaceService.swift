import Foundation

public struct GitWorkspaceService: Sendable {
    let executor: any GitCommandExecuting

    public init(executor: any GitCommandExecuting) {
        self.executor = executor
    }

    public func worktrees(in repository: URL) async throws -> [GitWorktreeDescriptor] {
        try await GitWorkspaceParsing.inventory(output(repository, ["worktree", "list", "--porcelain", "-z"]))
    }

    public func inspect(_ directory: URL) async throws -> GitCheckoutSnapshot {
        let top = try await text(directory, ["rev-parse", "--show-toplevel"])
        let canonical = URL(fileURLWithPath: top)
        let common = try await text(canonical, ["rev-parse", "--path-format=absolute", "--git-common-dir"])
        let head = try await text(canonical, ["rev-parse", "--verify", "HEAD"])
        guard GitWorkspaceParsing.objectID(head) else { throw GitExecutionError.incompleteOutput }
        let branchResult = try await command(canonical, ["symbolic-ref", "--quiet", "--short", "HEAD"])
        guard [0, 1].contains(branchResult.status) else { throw failure(branchResult) }
        let branch = branchResult.status == 0 ? try GitWorkspaceParsing.text(branchResult.stdout) : nil
        let status = try await output(canonical, ["status", "--porcelain=v1", "-z", "--untracked-files=all"])
        let confirmed = try await text(canonical, ["rev-parse", "--verify", "HEAD"])
        guard head == confirmed else { throw GitWorkspaceError.staleReview }
        return GitCheckoutSnapshot(
            directory: canonical, commonDirectory: common, head: head, branch: branch, status: status,
        )
    }

    public func review(source: URL, target: URL) async throws -> GitWorkspaceReview {
        let sourceState = try await inspect(source)
        let targetState = try await inspect(target)
        guard sourceState.commonDirectory == targetState.commonDirectory else {
            throw GitWorkspaceError.differentRepository
        }
        let base = try await text(source, ["merge-base", sourceState.head, targetState.head])
        guard GitWorkspaceParsing.objectID(base) else { throw GitExecutionError.incompleteOutput }
        let paths = try await output(
            source,
            ["diff", "--name-only", "--no-renames", "-z", base, sourceState.head, "--"],
        )
        let log = try await text(source, ["log", "--format=%h %s", "--max-count=51", "\(base)..\(sourceState.head)"])
        let commits = log.split(separator: "\n").map(String.init)
        guard try await inspect(source) == sourceState, try await inspect(target) == targetState else {
            throw GitWorkspaceError.staleReview
        }
        return try GitWorkspaceReview(
            source: sourceState, target: targetState, base: base,
            committedPaths: GitWorkspaceParsing.paths(paths).sorted(),
            sourceUncommittedPaths: GitWorkspaceParsing.statusPaths(sourceState.status),
            targetUncommittedPaths: GitWorkspaceParsing.statusPaths(targetState.status),
            commits: Array(commits.prefix(50)), commitsTruncated: commits.count > 50, observedAt: Date(),
        )
    }

    public func diff(path: String, review: GitWorkspaceReview) async throws -> String {
        guard (review.committedPaths + review.sourceUncommittedPaths).contains(path),
              !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else {
            throw GitWorkspaceError.invalidPath
        }
        guard try await inspect(review.source.directory) == review.source else { throw GitWorkspaceError.staleReview }
        let tracked = try await command(review.source.directory, [
            "--literal-pathspecs", "ls-files", "--error-unmatch", "--", path,
        ])
        if tracked.status != 0 {
            guard tracked.status == 1 else { throw failure(tracked) }
            let basePaths = try await output(review.source.directory, [
                "--literal-pathspecs", "ls-tree", "--name-only", "-z", review.base, "--", path,
            ])
            guard !basePaths.isEmpty else { throw GitWorkspaceError.untrackedFile }
        }
        return try await text(review.source.directory, [
            "--literal-pathspecs", "diff", "--no-ext-diff", "--no-textconv", review.base, "--", path,
        ])
    }

    public func text(_ directory: URL, _ arguments: [String]) async throws -> String {
        try await GitWorkspaceParsing.text(output(directory, arguments))
    }

    public func output(_ directory: URL, _ arguments: [String]) async throws -> Data {
        let result = try await command(directory, arguments)
        guard result.status == 0 else { throw failure(result) }
        return result.stdout
    }

    public func command(
        _ directory: URL, _ arguments: [String], changesRepository: Bool = false,
    ) async throws -> GitCommandResult {
        let result = try await executor.execute(GitCommandRequest(
            directory: directory, arguments: arguments, changesRepository: changesRepository,
        ))
        guard !result.stdoutTruncated, !result.stderrTruncated else { throw GitExecutionError.incompleteOutput }
        return result
    }

    func failure(_ result: GitCommandResult) -> GitExecutionError {
        .failed(status: result.status, detail: String(bytes: result.stderr.prefix(4096), encoding: .utf8) ?? "")
    }
}
