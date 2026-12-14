import Foundation

/// Whether a worker's branch reached the project's default branch, read from Git only.
/// A branch without own commits counts as integrated ("no changes"); a squash or cherry-pick does
/// not, because ancestry cannot prove that its commits are contained.
public enum GitWorkerIntegration: Equatable, Sendable {
    case integrated(defaultBranch: String)
    case notIntegrated(String)
    /// The repository answered and has no such branch: a worker that cleaned up, or a wrong name.
    case branchMissing(String)
    case unknown(String)

    public var isIntegrated: Bool {
        if case .integrated = self {
            return true
        }
        return false
    }

    public var reason: String {
        switch self {
        case let .integrated(branch): "in \(branch) enthalten"
        case let .notIntegrated(detail), let .branchMissing(detail), let .unknown(detail): detail
        }
    }
}

public extension GitParallelWork {
    /// The default branch is `origin/HEAD`'s target, else `main`, else `master`. Local and
    /// remote-tracking tips both count: a lead may integrate in another worktree and push.
    static func workerIntegration(
        branch: String, repository: URL, executor: any GitCommandExecuting,
    ) async -> GitWorkerIntegration {
        let service = GitWorkspaceService(executor: executor)
        do {
            let tip = try await service.command(
                repository, ["rev-parse", "--verify", "--quiet", "--end-of-options", "refs/heads/\(branch)^{commit}"],
            )
            guard tip.status == 0 else { return .branchMissing("Branch \(branch) fehlt") }
            guard let main = try await defaultBranch(in: repository, service: service) else {
                return .unknown("Standardbranch nicht bestimmbar")
            }
            for target in ["refs/heads/\(main)", "refs/remotes/origin/\(main)"] {
                let included = try await service.command(repository, ["merge-base", "--is-ancestor", branch, target])
                if included.status == 0 {
                    return .integrated(defaultBranch: main)
                }
            }
            return .notIntegrated("Branch \(branch) ist nicht per Abstammung in \(main) enthalten")
        } catch {
            return .unknown("Git antwortet nicht: \(error.localizedDescription)")
        }
    }

    static func defaultBranch(in repository: URL, service: GitWorkspaceService) async throws -> String? {
        let remote = try await service.command(
            repository, ["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"],
        )
        if remote.status == 0, let name = String(bytes: remote.stdout, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines), name.hasPrefix("origin/") {
            return String(name.dropFirst("origin/".count))
        }
        for candidate in ["main", "master"] {
            let exists = try await service.command(
                repository, ["show-ref", "--verify", "--quiet", "refs/heads/\(candidate)"],
            )
            if exists.status == 0 {
                return candidate
            }
        }
        return nil
    }
}

/// Where the main checkout stands against the project's default branch (TerminalCockpit #104).
public struct GitMainCheckoutBase: Equatable, Sendable {
    /// Nil when Git names no default branch.
    public let defaultBranch: String?
    /// HEAD equals `origin/<default>`, or the repository has no `origin` remote at all.
    public let levelWithOrigin: Bool
    /// The commit a new worker worktree branches from: the newer of `origin/<default>` and the local
    /// default branch (the remote one only while the local one is its ancestor), else nil for HEAD.
    public let startPoint: String?
}

public extension GitParallelWork {
    /// Read-only; no fetch: `origin/<default>` is the last fetched state.
    static func mainCheckoutBase(repository: URL, executor: any GitCommandExecuting) async -> GitMainCheckoutBase {
        let service = GitWorkspaceService(executor: executor)
        guard let main = try? await defaultBranch(in: repository, service: service) else {
            return .init(defaultBranch: nil, levelWithOrigin: false, startPoint: nil)
        }
        func commit(_ ref: String) async -> String? {
            let result = try? await service.command(
                repository, ["rev-parse", "--verify", "--quiet", "--end-of-options", "\(ref)^{commit}"],
            )
            let id = result.flatMap { $0.status == 0 ? String(bytes: $0.stdout, encoding: .utf8) : nil }?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return id.flatMap { GitWorkspaceParsing.objectID($0) ? $0 : nil }
        }
        let hasOrigin = await (try? service.text(repository, ["remote"]))?.split(separator: "\n").contains("origin")
        let head = await commit("HEAD")
        let local = await commit("refs/heads/\(main)")
        let remote = await commit("refs/remotes/origin/\(main)")
        var startPoint = local
        if let remote {
            let behind = if let local {
                await (try? service.command(repository, ["merge-base", "--is-ancestor", local, remote]))?.status == 0
            } else {
                true
            }
            startPoint = behind ? remote : local
        }
        return .init(
            defaultBranch: main,
            levelWithOrigin: remote == nil ? hasOrigin == false : head != nil && head == remote,
            startPoint: startPoint,
        )
    }
}
