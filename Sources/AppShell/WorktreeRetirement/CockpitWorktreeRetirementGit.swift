import Foundation
import ProjectFeature

/// Git side of the worktree retirement: one inventory per project and pass, then the native removals.
/// Every change is `git worktree remove` (through `GitWorktrees.removeIfUntouched`, or without force for
/// rewritten-integrated work) or `git branch -d` (`-D` only for proven rewritten-integrated work, see
/// `CockpitWorktreeRetirementContent.swift`); no remote branch is touched and no broad prune runs.
struct CockpitWorktreeRetirementGit: Sendable {
    typealias Plan = CockpitWorktreeRetirementPlan

    struct Branch: Equatable, Sendable {
        let name: String
        let tip: String
        let committedAt: Date
    }

    struct Inventory: Equatable, Sendable {
        var repository: URL
        var defaultBranch: String
        /// origin's HEAD when the project has an origin; nil without one.
        var originTip: String?
        var hasOrigin = false
        var worktrees: [Plan.Worktree] = []
        var branches: [Branch] = []
        /// Branches whose tip is in the default branch.
        var integrated: Set<String> = []
        /// Branches whose tip is in origin's HEAD (equal to `integrated` without origin).
        var pushed: Set<String> = []
        /// Branches whose tip is in the delivered candidate revision.
        var delivered: Set<String> = []
        /// Branches not in the default branch whose content is (`Plan.WorktreeFacts.contentIntegrated`).
        var contentIntegrated: Set<String> = []
        /// The release channel's candidate branches of this project, when it has a channel.
        var release: ReleaseBranches?

        /// What content integration is judged against: origin's HEAD, without origin the default branch.
        var contentTarget: String? {
            hasOrigin ? originTip : "refs/heads/" + defaultBranch
        }

        func ownsBranch(_ name: String) -> Bool {
            name.hasPrefix(Plan.branchPrefix) || release.map { name.hasPrefix($0.prefix) } == true
        }
    }

    /// Candidate branches the release channel creates; `open` is its current candidate while not delivered
    /// or rejected, which is never removed.
    struct ReleaseBranches: Equatable, Sendable {
        let prefix: String
        var open: String?
    }

    let executor: any GitCommandExecuting

    /// A delivered candidate: its installed revision and the base it was assembled on.
    struct Delivery: Equatable, Sendable {
        let revision: String
        let base: String
    }

    func inventory(_ repository: URL, delivery: Delivery?, release: ReleaseBranches? = nil) async throws
        -> Inventory {
        guard let base = try await defaultBranch(repository) else { throw GitExecutionError.incompleteOutput }
        var inventory = Inventory(repository: repository, defaultBranch: base, release: release)
        inventory.worktrees = try await Plan.parseWorktrees(text(repository, ["worktree", "list", "--porcelain"]))
        let format = "--format=%(refname:short)%09%(objectname)%09%(committerdate:unix)"
        inventory.branches = try await text(repository, ["for-each-ref", format] + refPatterns(release))
            .split(separator: "\n").compactMap { line in
                let parts = line.split(separator: "\t").map(String.init)
                guard parts.count == 3, let time = TimeInterval(parts[2]) else { return nil }
                return Branch(name: parts[0], tip: parts[1], committedAt: Date(timeIntervalSince1970: time))
            }
        inventory.integrated = try await merged(into: "refs/heads/" + base, repository, release: release)
        inventory.hasOrigin = try await text(repository, ["remote"]).split(separator: "\n").contains("origin")
        if inventory.hasOrigin {
            inventory.originTip = try await originHead(repository)
            if let origin = inventory.originTip {
                inventory.pushed = try await merged(into: origin, repository, release: release)
            }
        } else {
            inventory.pushed = inventory.integrated
        }
        if let delivery {
            inventory.delivered = try await delivered(delivery, branches: inventory.branches, repository)
        }
        inventory.contentIntegrated = await contentIntegrated(inventory)
        return inventory
    }

    /// `refs/heads/cockpit/` and, with a release channel, its candidate branches.
    func refPatterns(_ release: ReleaseBranches?) -> [String] {
        ["refs/heads/cockpit/"] + (release.map { ["refs/heads/" + $0.prefix + "*"] } ?? [])
    }

    /// Branches the candidate brought in: their tip is in the delivered revision, not in its base and not
    /// on its first-parent chain, so a fresh branch without own commits never counts as delivered.
    private func delivered(_ delivery: Delivery, branches: [Branch], _ repository: URL) async throws -> Set<String> {
        guard try await commitExists(delivery.revision, repository), try await commitExists(delivery.base, repository)
        else { return [] }
        let chain = try await Set(text(repository, [
            "rev-list", "--first-parent", delivery.base + ".." + delivery.revision,
        ]).split(separator: "\n").map(String.init))
        let inside = try await merged(into: delivery.revision, repository, release: nil)
        let before = try await merged(into: delivery.base, repository, release: nil)
        return Set(branches.filter {
            inside.contains($0.name) && !before.contains($0.name) && !chain.contains($0.tip)
        }.map(\.name))
    }

    /// What `git status` says about a worktree; nil when it cannot be read. Ignored files count too:
    /// `git worktree remove` deletes them without asking, so only disposable build output may be there.
    func cleanliness(_ worktree: URL) async -> Plan.Cleanliness? {
        guard let changes = try? await run(worktree, [
            "status", "--porcelain", "--untracked-files=all", "--ignore-submodules=none",
        ]), changes.status == 0 else { return nil }
        guard changes.stdout.isEmpty else { return .changes }
        guard let ignored = try? await run(worktree, [
            "status", "--porcelain", "--ignored=traditional", "--untracked-files=normal",
        ]), ignored.status == 0 else { return nil }
        let kept = Self.string(ignored.stdout).split(separator: "\n").compactMap { line -> String? in
            guard line.hasPrefix("!! ") else { return nil }
            let path = String(line.dropFirst(3))
            return Plan.isDisposable(path) ? nil : path
        }
        return kept.first.map { .ignored($0) } ?? .clean
    }

    /// Native removal of a verified worktree and its branch; the branch goes even when the main
    /// checkout stands on another branch (`deleteIntegratedBranch`).
    func removeWorktree(_ worktree: Plan.Worktree, inventory: Inventory) async -> GitWorktrees.Removal {
        guard let branch = worktree.branch else { return .kept("kein Branch") }
        if !inventory.integrated.contains(branch), !inventory.pushed.contains(branch),
           inventory.contentIntegrated.contains(branch) {
            return await removeContentIntegratedWorktree(worktree, branch: branch, inventory: inventory)
        }
        let removal = await GitWorktrees.removeIfUntouched(
            directory: URL(fileURLWithPath: worktree.path), branch: branch,
            repository: inventory.repository, executor: executor,
        )
        guard await !CockpitWorktreeRetirementFiles.exists(worktree.path) else { return removal }
        guard await branchTip(branch, inventory.repository) != nil else { return .removed }
        return await deleteIntegratedBranch(branch, tip: worktree.head, inventory: inventory)
    }

    /// `git branch -d` for a branch no worktree uses, whose unchanged tip is in the default branch and in
    /// origin. `branch -d` judges against the main checkout's HEAD; when that stands elsewhere, the
    /// branch first tracks the local default branch, so `-d` checks against it instead (never `-D`).
    func deleteIntegratedBranch(_ branch: String, tip: String, inventory: Inventory) async -> GitWorktrees.Removal {
        let repository = inventory.repository
        guard inventory.ownsBranch(branch) else { return .kept("kein Cockpit-Branch") }
        guard await branchTip(branch, repository) == tip else { return .kept("Branch hat sich bewegt") }
        guard let trees = try? await text(repository, ["worktree", "list", "--porcelain"]),
              !Plan.parseWorktrees(trees).contains(where: { $0.branch == branch }) else {
            return .kept("Branch ist ausgecheckt")
        }
        guard await isAncestor(tip, of: "refs/heads/" + inventory.defaultBranch, repository) else {
            return .kept("nicht im Default-Branch")
        }
        if inventory.hasOrigin {
            guard let origin = inventory.originTip, await isAncestor(tip, of: origin, repository) else {
                return .kept("nicht nach origin gepusht")
            }
        }
        if await (try? run(repository, ["branch", "-d", branch], changes: true))?.status == 0 {
            return .removed
        }
        let upstream = try? await run(
            repository, ["branch", "--set-upstream-to=" + inventory.defaultBranch, branch], changes: true,
        )
        guard upstream?.status == 0 else { return .kept("branch -d verweigert") }
        if await (try? run(repository, ["branch", "-d", branch], changes: true))?.status == 0 {
            return .removed
        }
        _ = try? await run(repository, ["branch", "--unset-upstream", branch], changes: true)
        return .kept("branch -d verweigert")
    }

    // MARK: - Git reads

    func defaultBranch(_ repository: URL) async throws -> String? {
        let remote = try await run(repository, ["symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"])
        let name = Self.string(remote.stdout)
        if remote.status == 0, name.hasPrefix("origin/") {
            return String(name.dropFirst("origin/".count))
        }
        for candidate in ["main", "master"]
            where try await run(repository, ["show-ref", "--verify", "--quiet", "refs/heads/" + candidate])
            .status == 0 {
            return candidate
        }
        return nil
    }

    /// origin's advertised HEAD, only when its objects are here (otherwise nothing counts as pushed).
    func originHead(_ repository: URL) async throws -> String? {
        let result = try await executor.execute(GitCommandRequest(
            directory: repository, arguments: ["ls-remote", "origin", "HEAD"], timeout: 30,
        ))
        guard result.status == 0, let tip = Self.string(result.stdout).split(whereSeparator: \.isWhitespace).first
        else { return nil }
        let value = String(tip)
        return try await commitExists(value, repository) ? value : nil
    }

    private func merged(into revision: String, _ repository: URL, release: ReleaseBranches?) async throws
        -> Set<String> {
        try await Set(text(repository, [
            "for-each-ref", "--merged=" + revision, "--format=%(refname:short)",
        ] + refPatterns(release)).split(separator: "\n").map(String.init))
    }

    func commitExists(_ revision: String, _ repository: URL) async throws -> Bool {
        guard GitWorkspaceParsing.objectID(revision) else { return false }
        return try await run(repository, ["cat-file", "-e", revision + "^{commit}"]).status == 0
    }

    func branchTip(_ branch: String, _ repository: URL) async -> String? {
        guard let result = try? await run(repository, ["rev-parse", "--verify", "--quiet", "refs/heads/" + branch]),
              result.status == 0 else { return nil }
        return Self.string(result.stdout)
    }

    func isAncestor(_ revision: String, of target: String, _ repository: URL) async -> Bool {
        await (try? run(repository, ["merge-base", "--is-ancestor", revision, target]))?.status == 0
    }

    func text(_ directory: URL, _ arguments: [String]) async throws -> String {
        let result = try await run(directory, arguments)
        guard result.status == 0 else {
            throw GitExecutionError.failed(status: result.status, detail: Self.string(result.stderr))
        }
        return Self.string(result.stdout)
    }

    func run(_ directory: URL, _ arguments: [String], changes: Bool = false) async throws
        -> GitCommandResult {
        let result = try await executor.execute(GitCommandRequest(
            directory: directory, arguments: arguments, timeout: 30, changesRepository: changes,
        ))
        guard !result.stdoutTruncated, !result.stderrTruncated else { throw GitExecutionError.incompleteOutput }
        return result
    }

    static func string(_ data: Data) -> String {
        String(bytes: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}
