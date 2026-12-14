import CoreDomain
import Foundation
import ProjectFeature

/// TC#352: what a finished delegation leaves behind in Git. Its `cockpit-allowlist.json` ends with it: in the
/// main checkout that file gates every commit there, the lead's integration included, so it goes with the
/// report; a linked worktree keeps it until its tile closes, for a correction the lead may still ask for. A
/// worktree the safe removal keeps (unversioned evidence, uncommitted change, unmerged commit) is named to the
/// lead once instead of staying a log line.
enum CockpitDelegationAllowlistRelease {
    /// Reasons already told to a lead, per delegation: one notice per reason, not one per pass.
    @MainActor static var told: [String: String] = [:]

    /// Whether this moment ends the allowlist: the report only in the main checkout, the close always.
    static func releases(atReport: Bool, mainCheckout: Bool) -> Bool {
        !atReport || mainCheckout
    }

    /// Removes the delegation's own allowlist in `directory` when `releases` allows it; never another one's.
    @discardableResult
    static func release(_ delegationID: String, directory: String, atReport: Bool) -> Bool {
        let url = URL(fileURLWithPath: directory)
        guard releases(atReport: atReport, mainCheckout: WorktreeAllowlist.isMainCheckout(url)) else { return false }
        return WorktreeAllowlist.remove(delegationID: delegationID, in: url)
    }

    /// The lead's notice for a worktree or branch the safe removal kept; nil for a reason that is no content (an
    /// open session, the release queue): those settle by themselves.
    static func keptNotice(delegationID: String, worktree: String, branch: String, reason: String) -> String? {
        guard reason.hasPrefix("Worktree benutzt") || reason.hasPrefix("Stash-Eintrag")
            || reason.contains("ungemergter Commit") || reason.contains("Push nach origin offen")
            || reason.contains("nur der Branch bleibt")
        else { return nil }
        return "Cockpit: Worktree \(worktree) (Branch \(branch)) der abgeschlossenen Delegation \(delegationID) "
            + "bleibt stehen: \(reason). Belege committen oder bewusst verwerfen; das Cockpit entfernt nur "
            + "saubere, gemergte Worktrees (worktree remove ohne force, branch -d)."
    }
}

extension CockpitRootView {
    /// Off the main actor: a file read and a removal in the delegation's checkout.
    func releaseDelegationAllowlist(_ delegationID: String, directory: String?, atReport: Bool) {
        guard let directory else { return }
        Task.detached(priority: .utility) {
            guard CockpitDelegationAllowlistRelease.release(delegationID, directory: directory, atReport: atReport)
            else { return }
            CockpitOrchestrationLog.logger.notice(
                "delegation \(delegationID, privacy: .public) allowlist released (\(atReport ? "report" : "close"))",
            )
        }
    }

    /// The worker's checkout for a reported delegation: its link's worktree, else its tile's folder.
    func delegationDirectory(_ delegationID: String) -> String? {
        let links = CockpitWorkerLinks.shared
        guard let worker = links.worker(for: delegationID) else { return nil }
        return links.links[worker]?.worktree ?? allWorkspaceSessions.first { $0.id == worker }?.path
    }

    /// Tells the worker's lead once per reason why the finished delegation's worktree stays.
    func tellLeadAboutKeptWorktree(_ link: WorkerLink, reason: String) {
        guard let worktree = link.worktree, let branch = link.branch,
              CockpitDelegationAllowlistRelease.told[link.delegationID] != reason,
              let text = CockpitDelegationAllowlistRelease.keptNotice(
                  delegationID: link.delegationID, worktree: worktree, branch: branch, reason: reason,
              ),
              workspaceSessions.contains(where: { $0.id == link.parent }) else { return }
        CockpitDelegationAllowlistRelease.told[link.delegationID] = reason
        CockpitWorkerLinks.shared.queue(text, for: link.parent, sender: .cockpit)
    }
}
