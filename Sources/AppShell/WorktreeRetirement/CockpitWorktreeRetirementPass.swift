import Foundation
import PersistenceAPI
import ProjectFeature
import ReleaseChannelFeature

/// What keeps a worktree beyond Git: working directories of live processes, folders of pending
/// task-artifact cleanups, every registered project's checkout, branches of reported workers and
/// branches still in the release queue. A nil set means "not readable": then no worktree is removed.
/// Paths are normalized once when the guards are built; `blocks` only compares prefixes.
struct CockpitWorktreeRetirementGuards: Sendable {
    /// Process working directories and pending cleanup folders, normalized.
    var occupied: [String]?
    /// Every registered project's checkout, normalized.
    var canonical: Set<String> = []
    var endedBranches: Set<String> = []
    var enqueued: Set<String> = []

    func blocks(_ path: String) -> Bool {
        guard let occupied else { return true }
        let folder = CockpitWorktreeRetirementPlan.standardized(path)
        return occupied.contains { $0 == folder || $0.hasPrefix(folder + "/") }
    }

    func isCanonical(_ path: String) -> Bool {
        canonical.contains(CockpitWorktreeRetirementPlan.standardized(path))
    }
}

extension CockpitRootView {
    /// `workingDirectories`: one `lsof` reading for the whole pass, already normalized.
    func worktreeRetirementGuards(
        _ project: PersistedProject, workingDirectories: Set<String>?, canonical: Set<String>,
    ) async -> CockpitWorktreeRetirementGuards {
        let path = project.canonicalPath
        let pending = await (try? CockpitTaskArtifactCleanup.worker.pending())
        let folders = pending.map { receipts in
            receipts.flatMap { [$0.manifest.workingDirectory] + $0.manifest.artifacts.map(\.path) }
        }
        let (enqueued, occupied) = await Task.detached(priority: .utility) { () -> (Set<String>, [String]?) in
            let queue = Set(ReleaseChannelSummary.load(projectPath: path)?.entries.map(\.branch) ?? [])
            guard let workingDirectories, let folders else { return (queue, nil) }
            return (queue, Array(workingDirectories) + folders.map(CockpitWorktreeRetirementPlan.standardized))
        }.value
        return CockpitWorktreeRetirementGuards(
            occupied: occupied, canonical: canonical,
            endedBranches: Set(CockpitWorkerLinks.shared.links.values.filter(\.reported).compactMap(\.branch)),
            enqueued: enqueued,
        )
    }

    func retireListedWorktrees(
        _ inventory: CockpitWorktreeRetirementGit.Inventory, guards: CockpitWorktreeRetirementGuards,
        git: CockpitWorktreeRetirementGit, result: inout CockpitWorktreeRetirementResult,
    ) async {
        var removals = 0
        for (index, worktree) in inventory.worktrees.enumerated() {
            let facts = await worktreeFacts(
                worktree, isCanonical: index == 0 || guards.isCanonical(worktree.path),
                inventory: inventory, guards: guards, git: git,
            )
            switch CockpitWorktreeRetirementPlan.verdict(facts) {
            case .remove:
                guard removals < CockpitWorktreeRetirementPlan.worktreeRemovalsPerPass else { continue }
                removals += 1
                await removeWorktree(worktree, inventory: inventory, guards: guards, git: git, result: &result)
            case let .ask(what):
                result.questions.append((worktree.branch ?? "", worktree.head, worktree.path, what))
            case let .keep(reason):
                result.kept[worktree.path] = reason
            }
        }
    }

    private func worktreeFacts(
        _ worktree: CockpitWorktreeRetirementPlan.Worktree, isCanonical: Bool,
        inventory: CockpitWorktreeRetirementGit.Inventory, guards: CockpitWorktreeRetirementGuards,
        git: CockpitWorktreeRetirementGit,
    ) async -> CockpitWorktreeRetirementPlan.WorktreeFacts {
        var facts = CockpitWorktreeRetirementPlan.WorktreeFacts(worktree: worktree, isCanonical: isCanonical)
        guard !isCanonical, let branch = worktree.branch, branch.hasPrefix(CockpitWorktreeRetirementPlan.branchPrefix)
        else { return facts }
        facts.owned = worktreeIsOwned(worktree.path, guards: guards)
        guard !facts.owned else { return facts }
        let path = worktree.path, now = Date()
        facts.quietFor = await CockpitWorktreeRetirementFiles.quietFor(path, now: now)
        facts.clean = await git.cleanliness(URL(fileURLWithPath: path))
        // In origin counts as integrated (#104); `removeIfUntouched` checks the default branch again.
        facts.integrated = inventory.integrated.contains(branch) || inventory.pushed.contains(branch)
        facts.contentIntegrated = inventory.contentIntegrated.contains(branch)
        facts.delivered = inventory.delivered.contains(branch)
        facts.workerEnded = guards.endedBranches.contains(branch)
        facts.enqueued = guards.enqueued.contains(branch)
        return facts
    }

    /// An open tile, a live process, a reopen, a placement reservation, a running removal or a cleanup.
    private func worktreeIsOwned(_ path: String, guards: CockpitWorktreeRetirementGuards) -> Bool {
        worktreeOwners(path) > 0 || CockpitWorktreeRemovalFence.blocks(path) || guards.blocks(path)
    }

    private func removeWorktree(
        _ worktree: CockpitWorktreeRetirementPlan.Worktree, inventory: CockpitWorktreeRetirementGit.Inventory,
        guards: CockpitWorktreeRetirementGuards, git: CockpitWorktreeRetirementGit,
        result: inout CockpitWorktreeRetirementResult,
    ) async {
        // From here until Git is done no tile attaches to or launches into the folder; ownership is read
        // again in the same main-actor turn the fence closes.
        guard CockpitWorktreeRemovalFence.begin(worktree.path) else { return }
        defer { CockpitWorktreeRemovalFence.end(worktree.path) }
        // The pass's lsof reading can be minutes old: a process that moved in since keeps the folder.
        let current = await CockpitWorktreeRetirementFiles.processWorkingDirectories()
        let fresh = CockpitWorktreeRetirementGuards(occupied: current.map(Array.init))
        guard worktreeOwners(worktree.path) == 0, !fresh.blocks(worktree.path), !guards.blocks(worktree.path) else {
            result.kept[worktree.path] = "aktiver Owner"
            return
        }
        switch await git.removeWorktree(worktree, inventory: inventory) {
        case .removed:
            result.removedWorktrees.append(worktree.path)
        case let .kept(reason):
            result.kept[worktree.path] = "Git: " + reason
        }
    }

    func retireLooseBranches(
        _ inventory: CockpitWorktreeRetirementGit.Inventory, enqueued: Set<String>,
        git: CockpitWorktreeRetirementGit, result: inout CockpitWorktreeRetirementResult,
    ) async {
        let checkedOut = Set(inventory.worktrees.compactMap(\.branch)), now = Date()
        for branch in inventory.branches where !checkedOut.contains(branch.name) {
            // origin unreadable (offline, login): no verdict, neither removal nor a question.
            let originRead = !inventory.hasOrigin || inventory.originTip != nil
            let release = inventory.release.map { branch.name.hasPrefix($0.prefix) } == true
            let facts = CockpitWorktreeRetirementPlan.BranchFacts(
                branch: branch.name, tip: branch.tip,
                integrated: inventory.integrated.contains(branch.name),
                pushed: originRead ? inventory.pushed.contains(branch.name) : nil,
                contentIntegrated: inventory.contentIntegrated.contains(branch.name),
                enqueued: enqueued.contains(branch.name), quietFor: now.timeIntervalSince(branch.committedAt),
                releaseCandidate: release, releaseOpen: release && inventory.release?.open == branch.name,
            )
            switch CockpitWorktreeRetirementPlan.verdict(facts) {
            case .remove:
                let ancestor = facts.integrated && facts.pushed == true
                let removal = ancestor
                    ? await git.deleteIntegratedBranch(branch.name, tip: branch.tip, inventory: inventory)
                    : await git.deleteContentIntegratedBranch(branch.name, tip: branch.tip, inventory: inventory)
                if case .removed = removal {
                    result.removedBranches.append(branch.name)
                }
            case let .ask(what):
                result.questions.append((branch.name, branch.tip, "nur Branch", what))
            case .keep:
                continue
            }
        }
    }

    /// One note per project with the branch states not asked before; the lead, else the coordinator chat.
    func askLeadAboutUnintegratedWork(
        _ project: PersistedProject, inventory: CockpitWorktreeRetirementGit.Inventory,
        _ questions: [(branch: String, tip: String, place: String, what: String)],
    ) async {
        let asked = CockpitWorktreeRetirementState.remembered(CockpitWorktreeRetirementState.askedKey)
        let key = { (item: (branch: String, tip: String, place: String, what: String)) in
            inventory.repository.path + "|" + item.branch + "|" + item.tip
        }
        let new = questions.filter { !asked.contains(key($0)) }
        guard let text = CockpitWorktreeRetirementPlan.leadQuestion(project: project.name, items: new) else { return }
        let lead = projectLeadIsReachable(project.id)
            ? orchestration?.projectLead(for: project.id).flatMap(projectLeadSession) : nil
        if let lead {
            CockpitWorkerLinks.shared.queue(text, for: lead.id, sender: .cockpit)
        } else {
            await orchestration?.noteInChat(text)
        }
        CockpitWorktreeRetirementState.remember(new.map(key), in: CockpitWorktreeRetirementState.askedKey)
    }
}
