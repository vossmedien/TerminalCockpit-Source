import Foundation
import ProjectFeature
import ReleaseChannelFeature

/// Work that reached the default branch rewritten: the release channel brings entries in as new commits
/// (`…-main`/`…-on-main` branches, cherry-picks, squashes), so the original task branch is never an
/// ancestor and `branch -d` refuses it forever. Such a branch counts as integrated when merging it into the
/// target is a clean no-op (`git merge-tree --write-tree` gives exactly the target's tree). Target is
/// origin's HEAD, without origin the local default branch. Then, and only after every check ran again on
/// the unchanged tip, the worktree goes through a plain `git worktree remove` and the branch through
/// `git branch -D` (user approval 19.11.2026 for states without content loss). Never forced on the
/// worktree, never a remote branch.
extension CockpitWorktreeRetirementGit {
    /// Branches outside the default branch and origin whose content is in the target.
    func contentIntegrated(_ inventory: Inventory) async -> Set<String> {
        guard let target = inventory.contentTarget else { return [] }
        var result: Set<String> = []
        for branch in inventory.branches where !inventory.integrated.contains(branch.name)
            || (inventory.hasOrigin && !inventory.pushed.contains(branch.name)) {
            if await contentIsIn(branch.tip, target: target, inventory.repository) {
                result.insert(branch.name)
            }
        }
        return result
    }

    /// A clean no-op merge into `target`; any failure reads as "not integrated". A patch-equal answer of
    /// `git cherry` alone is no proof: patch ids ignore whitespace (an indentation change in Python would
    /// read as "already there") and a later revert in the target. A cherry-picked or squashed branch whose
    /// lines the target did not change since passes this check; anything else stays and is asked about.
    func contentIsIn(_ tip: String, target: String, _ repository: URL) async -> Bool {
        guard let tree = try? await text(repository, ["rev-parse", "--verify", "--quiet", target + "^{tree}"]),
              let merge = try? await run(repository, ["merge-tree", "--write-tree", "--no-messages", target, tip])
        else { return false }
        return Plan.mergeIsNoOp(status: merge.status, output: Self.string(merge.stdout), targetTree: tree)
    }

    /// A closed worker's worktree right after `GitWorktrees.removeIfUntouched` refused it: removed when its
    /// branch came in rewritten. nil when the branch is not content-integrated (the refusal stands).
    func removeIfContentIntegrated(worktree path: String, branch: String, repository: URL) async
        -> GitWorktrees.Removal? {
        guard branch.hasPrefix(Plan.branchPrefix),
              let base = try? await defaultBranch(repository),
              let list = try? await text(repository, ["worktree", "list", "--porcelain"]),
              let remotes = try? await text(repository, ["remote"]) else { return nil }
        var inventory = Inventory(repository: repository, defaultBranch: base)
        inventory.worktrees = Plan.parseWorktrees(list)
        inventory.hasOrigin = remotes.split(separator: "\n").contains("origin")
        if inventory.hasOrigin {
            inventory.originTip = try? await originHead(repository)
        }
        let target = Plan.standardized(path)
        let listed = inventory.worktrees.dropFirst().filter { $0.branch == branch }
        let match = listed.first { Plan.standardized($0.path) == target }
        guard let worktree = match, !worktree.locked, !worktree.prunable, let goal = inventory.contentTarget,
              await contentIsIn(worktree.head, target: goal, repository) else { return nil }
        return await removeContentIntegratedWorktree(worktree, branch: branch, inventory: inventory)
    }

    /// Plain `git worktree remove`, then `branch -D`: only for the clean worktree on its own unchanged branch
    /// without a stash entry, whose content is in the target, checked again right here.
    func removeContentIntegratedWorktree(
        _ worktree: Plan.Worktree, branch: String, inventory: Inventory,
    ) async -> GitWorktrees.Removal {
        let directory = URL(fileURLWithPath: worktree.path)
        guard inventory.ownsBranch(branch), branch.hasPrefix(Plan.branchPrefix) else {
            return .kept("kein Cockpit-Branch")
        }
        guard await (try? text(directory, ["symbolic-ref", "-q", "HEAD"])) == "refs/heads/" + branch,
              await (try? text(directory, ["rev-parse", "HEAD"])) == worktree.head,
              await branchTip(branch, inventory.repository) == worktree.head else {
            return .kept("Worktree hat sich bewegt")
        }
        guard await cleanliness(directory) == .clean else { return .kept("Worktree nicht sauber") }
        if let reason = await contentGap(branch, tip: worktree.head, inventory: inventory) {
            return .kept(reason)
        }
        let removal = try? await run(
            inventory.repository, ["worktree", "remove", worktree.path], changes: true,
        )
        guard removal?.status == 0 else { return .kept("worktree remove verweigert") }
        return await deleteContentIntegratedBranch(branch, tip: worktree.head, inventory: inventory)
    }

    /// `git branch -D` for a branch no worktree uses, with an unchanged tip whose content is in the target.
    func deleteContentIntegratedBranch(_ branch: String, tip: String, inventory: Inventory) async
        -> GitWorktrees.Removal {
        let repository = inventory.repository
        guard inventory.ownsBranch(branch) else { return .kept("kein Cockpit-Branch") }
        guard await branchTip(branch, repository) == tip else { return .kept("Branch hat sich bewegt") }
        guard let trees = try? await text(repository, ["worktree", "list", "--porcelain"]),
              !Plan.parseWorktrees(trees).contains(where: { $0.branch == branch }) else {
            return .kept("Branch ist ausgecheckt")
        }
        if let reason = await contentGap(branch, tip: tip, inventory: inventory) {
            return .kept(reason)
        }
        guard await (try? run(repository, ["branch", "-D", branch], changes: true))?.status == 0 else {
            return .kept("branch -D verweigert")
        }
        return .removed
    }

    /// Why the branch's content may not be lost: a stash entry made on it, or content outside the target.
    private func contentGap(_ branch: String, tip: String, inventory: Inventory) async -> String? {
        guard let stashes = try? await text(inventory.repository, ["stash", "list", "--format=%gs"]) else {
            return "Stash nicht lesbar"
        }
        let marker = "on \(branch.lowercased()):"
        if stashes.lowercased().split(separator: "\n").contains(where: { $0.contains(marker) }) {
            return "Stash-Eintrag auf \(branch) vorhanden"
        }
        guard let target = inventory.contentTarget,
              await contentIsIn(tip, target: target, inventory.repository) else {
            return "Inhalt nicht im Default-Branch"
        }
        return nil
    }
}

extension CockpitRootView {
    /// After a worker tile closed and `removeIfUntouched` refused: work delivered rewritten (cherry-pick,
    /// `…-on-main`) goes now, not at the next 30-minute pass, under the retirement pass's guards: no
    /// process in the folder (`lsof`, unreadable keeps it), no open tile, the branch not in the release
    /// queue. nil: nothing to do here.
    func retireRewrittenWorktree(
        _ worktree: String, _ branch: String, _ repository: String,
    ) async -> GitWorktrees.Removal? {
        guard await CockpitWorktreeRetirementFiles.exists(worktree) else { return nil }
        let queued = await Task.detached(priority: .utility) {
            ReleaseChannelSummary.load(projectPath: repository)?.entries.contains { $0.branch == branch } ?? false
        }.value
        let processes = await CockpitWorktreeRetirementFiles.processWorkingDirectories()
        guard !queued, !CockpitWorktreeRetirementGuards(occupied: processes.map(Array.init)).blocks(worktree),
              worktreeOwners(worktree) == 0 else { return nil }
        return await CockpitWorktreeRetirementGit(executor: CockpitGitWorkspace.executor)
            .removeIfContentIntegrated(worktree: worktree, branch: branch, repository: URL(fileURLWithPath: repository))
    }
}
