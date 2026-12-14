import Foundation

/// TC#352: what the safe removal of a finished worker's worktree says and how its branch goes with `-d`.
extension GitWorktrees {
    /// Names what keeps the worktree, so the lead's notice says which evidence folder or commit is left (TC#352).
    static func usedReason(head: String, branch: String, status: String, unique: String) -> String {
        // `output` trims the whole text, so the first line may have lost its leading status blank.
        let lines = status.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let named = { (lines: [String]) in
            lines.prefix(3).map { line in line.drop { $0 != " " }.trimmingCharacters(in: .whitespaces) }
                .joined(separator: ", ") + (lines.count > 3 ? " (+\(lines.count - 3))" : "")
        }
        let untracked = lines.filter { $0.hasPrefix("?? ") }, changed = lines.filter { !$0.hasPrefix("?? ") }
        var parts: [String] = []
        if head != "refs/heads/" + branch {
            parts.append("HEAD \(head.isEmpty ? "losgelöst" : head)")
        }
        if !untracked.isEmpty {
            parts.append("unversioniert: \(named(untracked))")
        }
        if !changed.isEmpty {
            parts.append("uncommittet: \(named(changed))")
        }
        if unique != "0" {
            parts.append("\(unique) ungemergte Commits")
        }
        return "Worktree benutzt (\(parts.joined(separator: "; ")))"
    }

    /// The upstream keys a branch had before `trackOriginDefault` changed them; nil keys were unset.
    struct PriorUpstream: Equatable, Sendable {
        let remote: String?
        let merge: String?
    }

    /// Sets `origin/<default>` as upstream when that ref exists, so `branch -d` accepts a branch origin
    /// already holds while the local default branch lags. Any failure leaves `-d` to judge against HEAD.
    /// Returns the upstream it replaced, nil when it changed nothing, so a refused `-d` can put it back (TC#382).
    static func trackOriginDefault(
        _ branch: String, repository: URL, executor: any GitCommandExecuting,
    ) async -> PriorUpstream? {
        let service = GitWorkspaceService(executor: executor)
        guard let base = try? await GitParallelWork.defaultBranch(in: repository, service: service),
              let known = try? await service.command(
                  repository, ["rev-parse", "--verify", "--quiet", "refs/remotes/origin/\(base)"],
              ), known.status == 0 else { return nil }
        let read = { (key: String) async -> String? in
            guard let result = try? await service.command(repository, ["config", "--get", "branch.\(branch).\(key)"]),
                  result.status == 0 else { return nil }
            return String(bytes: result.stdout, encoding: .utf8)?.trimmingCharacters(in: .newlines)
        }
        let prior = await PriorUpstream(remote: read("remote"), merge: read("merge"))
        guard let set = try? await service.command(
            repository, ["branch", "--set-upstream-to=origin/\(base)", branch], changesRepository: true,
        ), set.status == 0 else { return nil }
        return prior
    }

    /// Writes back the upstream keys `trackOriginDefault` replaced: a kept branch keeps the tracking it had.
    static func restoreUpstream(
        _ prior: PriorUpstream, of branch: String, repository: URL, executor: any GitCommandExecuting,
    ) async {
        let service = GitWorkspaceService(executor: executor)
        for (key, value) in [("remote", prior.remote), ("merge", prior.merge)] {
            let name = "branch.\(branch).\(key)"
            _ = try? await service.command(
                repository, value.map { ["config", name, $0] } ?? ["config", "--unset", name], changesRepository: true,
            )
        }
    }
}
