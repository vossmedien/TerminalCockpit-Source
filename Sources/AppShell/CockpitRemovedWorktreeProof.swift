import Foundation
import ProjectFeature

/// What Git answered about a branch, or the last commit a link, a handback or the book named.
struct WorktreeIntegrationProof: Equatable {
    var isIntegrated = false
    var commit: String?
    var defaultBranch: String?
    /// The branch still stands on its start point: nothing of its own was ever committed.
    var hasNoOwnWork = false
    var reason = ""
}

/// What Git proves about a worker tile whose worktree is gone, read from the repository only.
extension CockpitRemovedWorktrees {
    /// The branch's tip, else the last commit a link, a handback or the completion book named. Both count
    /// only when Git proves them in the default branch; an unreadable repository proves nothing, and a
    /// branch still standing on its start point proves no work of its own.
    static func integration(
        branch: String?, commit: String?, repository: String?, startedAt: Date? = nil,
        branchNameIsProven: Bool = true, executor: any GitCommandExecuting,
    ) async -> WorktreeIntegrationProof {
        guard let repository else { return .init(reason: "Projekt unbekannt") }
        let url = URL(fileURLWithPath: repository)
        let service = GitWorkspaceService(executor: executor)
        guard await (try? service.inspect(url)) != nil else { return .init(reason: "Projektordner nicht lesbar") }
        if let branch {
            switch await tip(of: branch, repository: url, service: service) {
            case let .commit(tip):
                return await branchProof(
                    branch: branch, tip: tip, repository: url, service: service, executor: executor,
                )
            case let .unreadable(reason):
                return .init(reason: reason)
            case .missing:
                break
            }
        }
        // A derived name from a link-less worker's folder never proves that the branch is gone.
        guard branchNameIsProven else {
            return .init(reason: branch.map {
                "Branch \($0) fehlt und sein Name ist für einen link-losen Worker nicht belegt"
            } ?? "Branch unbekannt")
        }
        guard let commit, GitWorkspaceParsing.objectID(commit) else {
            return .init(reason: branch
                .map { "Branch \($0) fehlt; kein Commit belegt" } ?? "Branch und Commit unbekannt")
        }
        return await commitProof(
            commit: commit, branch: branch, startedAt: startedAt, repository: url, service: service,
        )
    }

    /// What the branch itself proves: its tip in the default branch and at least one commit of its own.
    private static func branchProof(
        branch: String, tip: String, repository: URL, service: GitWorkspaceService,
        executor: any GitCommandExecuting,
    ) async -> WorktreeIntegrationProof {
        let result = await GitParallelWork.workerIntegration(
            branch: branch, repository: repository, executor: executor,
        )
        var main: String?
        if case let .integrated(defaultBranch) = result {
            main = defaultBranch
        }
        guard result.isIntegrated else {
            return .init(commit: tip, defaultBranch: main, reason: result.reason)
        }
        // A branch created and left on its start point is an ancestor of the default branch too, but
        // it holds no work: only its own progress from the creation point counts.
        guard let entries = await reflog(of: branch, repository: repository, service: service),
              let start = entries.last?.commit,
              let own = await commitCount(from: start, to: tip, repository: repository, service: service) else {
            return .init(
                commit: tip, defaultBranch: main,
                reason: "Branch \(branch) belegt keine eigene Arbeit (Verlauf nicht lesbar)",
            )
        }
        guard own > 0 else {
            return .init(
                commit: tip, defaultBranch: main, hasNoOwnWork: true,
                reason: "Branch \(branch) steht noch auf seinem Startpunkt; keine eigene Arbeit belegt",
            )
        }
        // A branch that only pulled the default branch forward (reflog: "merge …: Fast-forward") owns
        // no commit either, even though it advanced.
        let ownWork = entries.dropLast().contains {
            !$0.subject.hasPrefix("branch:") && !$0.subject.contains(": Fast-forward")
        }
        guard ownWork else {
            return .init(
                commit: tip, defaultBranch: main, hasNoOwnWork: true,
                reason: "Branch \(branch) hat keine eigene Arbeit; "
                    + "sein Fortschritt kam per Fast-Forward aus dem Default-Branch",
            )
        }
        return .init(isIntegrated: true, commit: tip, defaultBranch: main, reason: result.reason)
    }

    /// A commit a link, a handback or the book named. Git decides containment, the delegation start
    /// separates it from a baseline revision, and no other local branch may hold unintegrated successors.
    private static func commitProof(
        commit: String, branch _: String?, startedAt: Date?, repository: URL, service: GitWorkspaceService,
    ) async -> WorktreeIntegrationProof {
        guard let main = try? await GitParallelWork.defaultBranch(in: repository, service: service) else {
            return .init(commit: commit, reason: "Standardbranch nicht bestimmbar")
        }
        if let reason = await commitBlocker(commit, main: main, repository: repository, service: service) {
            return .init(commit: commit, defaultBranch: main, reason: reason)
        }
        guard let startedAt else {
            return .init(
                commit: commit, defaultBranch: main,
                reason: "Delegationsstart unbekannt; Commit \(commit.prefix(8)) ist nicht als eigene Arbeit belegbar",
            )
        }
        if await containedBefore(commit, startedAt: startedAt, main: main, repository: repository, service: service) {
            return .init(
                commit: commit, defaultBranch: main,
                reason: "Commit \(commit.prefix(8)) lag schon vor dem Delegationsstart in \(main) (Basis-Commit)",
            )
        }
        return .init(isIntegrated: true, commit: commit, defaultBranch: main)
    }

    /// Why the commit alone proves no integration, or nil when it does.
    private static func commitBlocker(
        _ commit: String, main: String, repository: URL, service: GitWorkspaceService,
    ) async -> String? {
        switch await unintegratedBranch(
            containing: commit, main: main, repository: repository, service: service,
        ) {
        case let .holder(holder):
            return "Commit \(commit.prefix(8)) liegt auch auf dem nicht integrierten Branch \(holder)"
        case let .unverifiable(reason):
            return "Commit \(commit.prefix(8)) ist nicht prüfbar: \(reason)"
        case .none:
            break
        }
        switch await containedInDefaultBranch(commit, main: main, repository: repository, service: service) {
        case .notContained:
            return "Commit \(commit.prefix(8)) ist nicht in \(main) enthalten"
        case let .unverifiable(reason):
            return "Commit \(commit.prefix(8)) ist nicht prüfbar: \(reason)"
        case .contained:
            return nil
        }
    }
}
