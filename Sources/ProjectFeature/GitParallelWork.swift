import Foundation

public enum GitParallelWork {
    public static func changes(in directory: URL, executor: any GitCommandExecuting) async -> CheckoutChanges? {
        await changes(in: directory, executor: executor) { await primary(of: $0.directory, executor: executor) }
    }

    /// A worktree's uncommitted paths plus what it committed since it left the line it branched from.
    /// `primary` resolves the repository's main checkout once per repository for a caller with many
    /// checkouts (`GitCheckoutChangesCache`). A hint for parallel work, not a review: the checkout is read
    /// once, without `review`'s repeated staleness reads (four full `git status` runs per worktree, two of
    /// them in the primary checkout).
    static func changes(
        in directory: URL, executor: any GitCommandExecuting,
        primary: @Sendable (GitCheckoutSnapshot) async -> GitPrimaryCheckout?,
    ) async -> CheckoutChanges? {
        let service = GitWorkspaceService(executor: executor)
        do {
            let checkout = try await service.inspect(directory)
            var files = try Set(GitWorkspaceParsing.statusPaths(checkout.status))
            guard let primary = await primary(checkout) else { return nil }
            if primary.directory.path != checkout.directory.path {
                guard let base = try await branchPoint(checkout, primary: primary, service: service) else {
                    return nil
                }
                let committed = try await service.output(
                    checkout.directory, ["diff", "--name-only", "--no-renames", "-z", base, checkout.head, "--"],
                )
                try files.formUnion(GitWorkspaceParsing.paths(committed))
            }
            return CheckoutChanges(
                directory: checkout.directory.path, repository: checkout.commonDirectory,
                branch: checkout.branch ?? "HEAD", files: files,
            )
        } catch { return nil }
    }

    /// The newest common ancestor a checkout has with the lines it may have branched from: the main
    /// checkout's HEAD together with the default-branch tips. Only a session's own commits count; the
    /// distance to a mainline that moved on is not its work (#109: release commits and other sessions'
    /// files were named to throwaway probes that changed nothing, because the main checkout sat on a
    /// side branch and a probe started from a newer origin/main).
    static func branchPoint(
        _ checkout: GitCheckoutSnapshot, primary: GitPrimaryCheckout, service: GitWorkspaceService,
    ) async throws -> String? {
        var newest: String?
        for candidate in [primary.head] + primary.mainline {
            let merged = try await service.command(checkout.directory, ["merge-base", checkout.head, candidate])
            guard merged.status == 0,
                  let base = try? GitWorkspaceParsing.text(merged.stdout),
                  GitWorkspaceParsing.objectID(base) else { continue }
            guard let current = newest else {
                newest = base
                if base == checkout.head {
                    break
                }
                continue
            }
            // Of two ancestors of the checkout, the one the other descends from is the later fork point.
            let descends = try await service.command(
                checkout.directory, ["merge-base", "--is-ancestor", current, base],
            )
            if descends.status == 0 {
                newest = base
                // A checkout on its own branch point has no own commits; no candidate beats that.
                if base == checkout.head {
                    break
                }
            }
        }
        return newest
    }

    /// The repository's default-branch tips, origin's HEAD first; refs that are not there are skipped.
    /// Read once per repository (see `primary(of:)`) and never taken from the main checkout's own branch.
    static func mainlineTips(in directory: URL, service: GitWorkspaceService) async -> [String] {
        var refs: [String] = []
        let symbolic = try? await service.command(directory, ["symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"])
        if symbolic?.status == 0, let text = try? GitWorkspaceParsing.text(symbolic?.stdout ?? Data()) {
            refs.append(text)
        }
        refs += ["refs/remotes/origin/main", "refs/remotes/origin/master", "refs/heads/main", "refs/heads/master"]
        var tips: [String] = []
        for ref in refs {
            let verify = try? await service.command(
                directory, ["rev-parse", "--verify", "--quiet", "--end-of-options", "\(ref)^{commit}"],
            )
            guard verify?.status == 0,
                  let head = try? GitWorkspaceParsing.text(verify?.stdout ?? Data()),
                  GitWorkspaceParsing.objectID(head), !tips.contains(head) else { continue }
            tips.append(head)
        }
        return tips
    }

    /// The repository's main checkout (first in `git worktree list`) and its HEAD; nil when unreadable.
    public static func primary(of directory: URL, executor: any GitCommandExecuting) async -> GitPrimaryCheckout? {
        let service = GitWorkspaceService(executor: executor)
        guard let main = try? await service.worktrees(in: directory).first,
              let head = try? await service.text(main.directory, ["rev-parse", "--verify", "HEAD"]),
              GitWorkspaceParsing.objectID(head) else { return nil }
        let mainline = await mainlineTips(in: main.directory, service: service)
        return GitPrimaryCheckout(directory: main.directory, head: head, mainline: mainline)
    }

    /// Porcelain cleanliness of a worktree on `branch`: no tracked or untracked change. Unlike
    /// `changes`, committed paths relative to a primary checkout that lags behind do not count.
    /// Nil when Git cannot be read.
    public static func worktreeIsClean(
        _ directory: URL, onBranch branch: String, executor: any GitCommandExecuting,
    ) async -> Bool? {
        guard let checkout = try? await GitWorkspaceService(executor: executor).inspect(directory) else { return nil }
        return checkout.isClean && checkout.branch == branch
    }

    /// Read the actual remote ref, not a stale tracking branch, and retain the accepted revision if supplied.
    /// `requiresPublication` false: a result the lead accepted need not be pushed yet, the push is the
    /// lead's (bmos 3f9e555c, 26.10.2026: accepted, merged into the local main, its tile stayed open).
    public static func worktreeIsCleanAndPushed(
        _ directory: URL, onBranch branch: String, atRevision revision: String? = nil,
        requiresPublication: Bool = true, executor: any GitCommandExecuting,
    ) async -> Bool {
        let service = GitWorkspaceService(executor: executor)
        do {
            let checkout = try await service.inspect(directory)
            guard checkout.isClean, checkout.branch == branch,
                  revision.map({ $0 == checkout.head }) ?? true else { return false }
            guard requiresPublication else { return try await service.inspect(directory) == checkout }
            let upstream = await (try? pushedToUpstream(checkout, service: service)) ?? false
            let published = upstream ? true : try await publishedDefaultIncludes(checkout, service: service)
            guard published else { return false }
            return try await service.inspect(directory) == checkout
        } catch { return false }
    }

    private static func pushedToUpstream(_ checkout: GitCheckoutSnapshot, service: GitWorkspaceService) async throws
        -> Bool {
        guard let branch = checkout.branch else { return false }
        let directory = checkout.directory
        let remote = try await service.text(directory, ["config", "--get", "branch.\(branch).remote"])
        let ref = try await service.text(directory, ["config", "--get", "branch.\(branch).merge"])
        guard !remote.isEmpty, remote != ".", !remote.hasPrefix("-"), ref.hasPrefix("refs/heads/") else { return false }
        let advertised = try await service.text(directory, ["ls-remote", "--exit-code", "--refs", remote, ref])
        let fields = advertised.split(whereSeparator: \.isWhitespace)
        return fields.count == 2 && fields[0] == checkout.head && fields[1] == ref
    }

    private static func publishedDefaultIncludes(
        _ checkout: GitCheckoutSnapshot, service: GitWorkspaceService,
    ) async throws -> Bool {
        // A merged worker need not publish a separate task branch. Read origin's real default tip;
        // missing local objects remain unconfirmed until the normal Git refresh fetches them.
        let advertised = try await service.text(checkout.directory, ["ls-remote", "--symref", "origin", "HEAD"])
        let rows = advertised.split(separator: "\n").map { $0.split(whereSeparator: \.isWhitespace) }
        guard rows.contains(where: { $0.count == 3 && $0[0] == "ref:" && $0[1].hasPrefix("refs/heads/")
                && $0[2] == "HEAD"
        }),
            let tip = rows.first(where: { $0.count == 2 && $0[1] == "HEAD" })?.first,
            GitWorkspaceParsing.objectID(String(tip)) else { return false }
        let included = try await service.command(
            checkout.directory, ["merge-base", "--is-ancestor", checkout.head, String(tip)],
        )
        return included.status == 0
    }

    /// Resolve the integration target from local refs and pin it to a commit for all subsequent reads.
    /// Prefer the remote-tracking ref when it includes the local default, otherwise keep the local ref.
    public static func integrationTarget(
        in directory: URL, service: GitWorkspaceService,
    ) async throws -> (name: String, ref: String, commit: String)? {
        guard let main = try await defaultBranch(in: directory, service: service) else { return nil }
        let local = "refs/heads/\(main)", remote = "refs/remotes/origin/\(main)"
        func commit(_ ref: String) async throws -> String? {
            let result = try await service.command(
                directory, ["rev-parse", "--verify", "--quiet", "--end-of-options", ref + "^{commit}"],
            )
            return result.status == 0 ? try GitWorkspaceParsing.text(result.stdout) : nil
        }
        let localCommit = try await commit(local)
        let remoteCommit = try await commit(remote)
        switch (localCommit, remoteCommit) {
        case let (localCommit?, remoteCommit?):
            let behind = try await service.command(
                directory, ["merge-base", "--is-ancestor", localCommit, remoteCommit],
            ).status == 0
            return behind ? ("origin/\(main)", remote, remoteCommit) : (main, local, localCommit)
        case let (localCommit?, nil): return (main, local, localCommit)
        case let (nil, remoteCommit?): return ("origin/\(main)", remote, remoteCommit)
        case (nil, nil): return nil
        }
    }

    /// The report uses the integration target. Legacy closure checks can ask for the primary
    /// checkout's HEAD, since their acceptance must not depend on a remote-tracking ref.
    public static func evidence(
        in directory: URL, executor: any GitCommandExecuting, againstPrimaryCheckout: Bool = false,
    ) async -> BranchEvidence? {
        let service = GitWorkspaceService(executor: executor)
        do {
            let source: GitCheckoutSnapshot
            let base: String
            let commits: [String]
            let target = againstPrimaryCheckout ? nil : try await integrationTarget(in: directory, service: service)
            if let target {
                source = try await service.inspect(directory)
                base = try await service.text(source.directory, ["merge-base", source.head, target.commit])
                guard GitWorkspaceParsing.objectID(base) else { return nil }
                let log = try await service.text(
                    source.directory, ["log", "--format=%h %s", "--max-count=20", "\(base)..\(source.head)"],
                )
                commits = log.split(separator: "\n").map(String.init)
            } else {
                guard let primary = try await service.worktrees(in: directory).first else { return nil }
                let review = try await service.review(source: directory, target: primary.directory)
                source = review.source
                base = review.base
                commits = Array(review.commits.prefix(20))
            }
            let stat = try await service.text(source.directory, ["diff", "--shortstat", base, source.head])
            if target != nil, try await service.inspect(source.directory) != source {
                return nil
            }
            return try BranchEvidence(
                branch: source.branch ?? "HEAD", base: String(base.prefix(10)),
                commits: commits, diffStat: stat, uncommitted: GitWorkspaceParsing.statusRows(source.status),
            )
        } catch { return nil }
    }
}
