import Foundation
import ProjectFeature

/// Low-level Git proof helpers for `CockpitRemovedWorktrees` (branch tip, reflog, containment).
/// Split from `CockpitRemovedWorktreeProof.swift` to keep both files inside the card's size gate.
extension CockpitRemovedWorktrees {
    enum BranchTip {
        case commit(String)
        case missing
        case unreadable(String)
    }

    /// `refs/heads/<branch>`'s commit, gone, or an answer Git could not give.
    static func tip(
        of branch: String, repository: URL, service: GitWorkspaceService,
    ) async -> BranchTip {
        let result: GitCommandResult
        do {
            result = try await service.command(
                repository, ["rev-parse", "--verify", "--quiet", "--end-of-options", "refs/heads/\(branch)^{commit}"],
            )
        } catch {
            return .unreadable("Branch \(branch) nicht prüfbar: \(error.localizedDescription)")
        }
        switch result.status {
        case 0:
            guard let tip = String(bytes: result.stdout, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines), GitWorkspaceParsing.objectID(tip) else {
                return .unreadable("Branch \(branch) nicht prüfbar: Antwort unvollständig")
            }
            return .commit(tip)
        case 1:
            return .missing
        case let status:
            return .unreadable("Branch \(branch) nicht prüfbar: Git-Status \(status)")
        }
    }

    /// The branch's own reflog, newest first: its commits and what moved it.
    static func reflog(
        of branch: String, repository: URL, service: GitWorkspaceService,
    ) async -> [(commit: String, subject: String)]? {
        guard let text = try? await service.text(repository, ["reflog", "show", "--format=%H%x09%gs", branch]) else {
            return nil
        }
        return text.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            let commit = String(parts[0])
            return GitWorkspaceParsing.objectID(commit) ? (commit, String(parts[1])) : nil
        }
    }

    /// How many commits the branch made since its creation point.
    static func commitCount(
        from start: String, to tip: String, repository: URL, service: GitWorkspaceService,
    ) async -> Int? {
        guard let result = try? await service.command(repository, ["rev-list", "--count", "\(start)..\(tip)"]),
              result.status == 0,
              let text = String(bytes: result.stdout, encoding: .utf8)?
              .trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return Int(text)
    }

    /// The answer about another local branch that holds the commit, or why Git could not answer.
    enum BranchHolder {
        case none
        case holder(String)
        case unverifiable(String)
    }

    /// A local branch that contains this commit but never reached the default branch: its successors
    /// could still be lost, so the commit alone proves nothing. An unanswered question proves nothing
    /// either and is named as such.
    static func unintegratedBranch(
        containing commit: String, main: String, repository: URL, service: GitWorkspaceService,
    ) async -> BranchHolder {
        let listed: GitCommandResult
        do {
            listed = try await service.command(
                repository, ["for-each-ref", "--contains", commit, "--format=%(refname:short)", "refs/heads/"],
            )
        } catch {
            return .unverifiable("Branch-Abfrage nicht möglich: \(error.localizedDescription)")
        }
        guard listed.status == 0, let text = String(bytes: listed.stdout, encoding: .utf8) else {
            return .unverifiable("Branch-Abfrage nicht prüfbar (Git-Status \(listed.status))")
        }
        for name in text.split(separator: "\n").map(String.init) where name != main {
            let included: GitCommandResult
            do {
                included = try await service.command(
                    repository, ["merge-base", "--is-ancestor", "refs/heads/\(name)", "refs/heads/\(main)"],
                )
            } catch {
                return .unverifiable("Integration von \(name) nicht prüfbar: \(error.localizedDescription)")
            }
            switch included.status {
            case 0: continue
            case 1: return .holder(name)
            case let status: return .unverifiable("Integration von \(name) nicht prüfbar (Git-Status \(status))")
            }
        }
        return .none
    }

    /// True when the commit was already in the default branch before the delegation started: a
    /// handback may name that baseline revision, and it says nothing about the worker's work.
    static func containedBefore(
        _ commit: String, startedAt: Date, main: String, repository: URL, service: GitWorkspaceService,
    ) async -> Bool {
        let stamp = ISO8601DateFormatter().string(from: startedAt)
        for target in ["refs/heads/\(main)", "refs/remotes/origin/\(main)"] {
            guard let result = try? await service.command(
                repository, ["rev-list", "-1", "--before=\(stamp)", target],
            ), result.status == 0,
            let tip = String(bytes: result.stdout, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines), GitWorkspaceParsing.objectID(tip) else { continue }
            let ancestor = try? await service.command(
                repository, ["merge-base", "--is-ancestor", commit, tip],
            )
            if ancestor?.status == 0 {
                return true
            }
        }
        return false
    }

    enum Containment {
        case contained
        case notContained
        case unverifiable(String)
    }

    /// A local or pushed default branch both count: a lead may integrate in another worktree.
    /// Exit 1 is Git's "not contained"; any other status or a throw proves nothing. A target that
    /// does not exist (no remote in the lab repository) is no evidence either way and is skipped.
    static func containedInDefaultBranch(
        _ commit: String, main: String, repository: URL, service: GitWorkspaceService,
    ) async -> Containment {
        var unverifiable = ["kein vergleichbarer Default-Branch"]
        for target in ["refs/heads/\(main)", "refs/remotes/origin/\(main)"] {
            guard let exists = try? await service.command(
                repository, ["rev-parse", "--verify", "--quiet", "--end-of-options", target],
            ), exists.status == 0 else { continue }
            unverifiable = []
            do {
                let result = try await service.command(repository, ["merge-base", "--is-ancestor", commit, target])
                switch result.status {
                case 0: return .contained
                case 1: continue
                case let status: unverifiable.append("Git-Status \(status) für \(target)")
                }
            } catch {
                unverifiable.append(error.localizedDescription)
            }
        }
        return unverifiable.isEmpty ? .notContained : .unverifiable(unverifiable.joined(separator: "; "))
    }
}
