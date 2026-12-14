import Foundation
import ProjectFeature
import ReleaseChannelFeature

extension CockpitRootView {
    /// The content reason the safe removal kept the worktree for (unversioned, uncommitted, unmerged), else nil.
    @discardableResult
    func retireLocalWorktree(
        delegationID: String, repository: String, worktree: String?, branch: String?,
        pendingManifest: Bool, executor: any GitCommandExecuting,
    ) async -> String? {
        let queued = if worktree != nil, let branch {
            await Task.detached(priority: .utility) {
                ReleaseChannelSummary.load(projectPath: repository)?.entries.contains { $0.branch == branch } ?? false
            }.value
        } else {
            false
        }
        if let blocker = CockpitWorkerRetirement.worktreeBlocker(
            worktree: worktree, branch: branch, repository: repository,
            owners: worktreeOwners(worktree), pendingManifest: pendingManifest, queued: queued,
        ) {
            CockpitWorkerRetention.note(delegationID, "Worktree bleibt: \(blocker)")
            return nil
        }
        guard let worktree, let branch, await GitWorktrees.exists(worktree) else { return nil }
        // From here until Git is done no tile attaches to or launches into the worktree; ownership is
        // checked again in the same main-actor turn the fence closes.
        guard CockpitWorktreeRemovalFence.begin(worktree) else { return nil }
        defer { CockpitWorktreeRemovalFence.end(worktree) }
        guard worktreeOwners(worktree) == 0 else {
            CockpitWorkerRetention.note(delegationID, "Worktree bleibt: Session wieder geöffnet")
            return nil
        }
        var removal = await GitWorktrees.removeIfUntouched(
            directory: URL(fileURLWithPath: worktree), branch: branch,
            repository: URL(fileURLWithPath: repository), executor: executor,
        )
        if case .kept = removal, let content = await retireRewrittenWorktree(worktree, branch, repository) {
            removal = content
        }
        switch removal {
        case .removed:
            CockpitOrchestrationLog.logger.notice(
                "worker \(delegationID, privacy: .public) worktree and branch removed",
            )
            return nil
        case let .kept(reason):
            CockpitWorkerRetention.note(delegationID, "Worktree bleibt: \(reason)")
            return reason
        }
    }

    /// Every session, the retiring one included, whose visible tile, live process or reopen is in the worktree,
    /// and a follow-up that took it over and has no tile yet (#104).
    func worktreeOwners(_ worktree: String?) -> Int {
        guard let worktree else { return 0 }
        let successor = CockpitWorkerPlacements.reservation(of: worktree) == nil ? 0 : 1
        return successor + CockpitWorktreeRemovalFence.owners(of: worktree, uses: allWorkspaceSessions.map { session in
            let activity = runtimeStore.runtime(for: session.id)?.activity
            let live = [.starting, .running, .stopping].contains(activity)
                || CockpitSessionReopenControl.openingTargets[session.id] != nil
            return (session.path, workspaceTiles.isVisible(session.id) || live)
        })
    }
}
