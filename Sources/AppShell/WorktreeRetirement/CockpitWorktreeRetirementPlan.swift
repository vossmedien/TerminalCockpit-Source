import Foundation

/// Which task worktrees and local task branches the Cockpit may remove (user rule 18.11.2026: per
/// repository only the default branch and actively worked worktrees stay). The decision is pure; Git is
/// read and changed by `CockpitWorktreeRetirementGit`, which keeps the native refusals of
/// `git worktree remove` and `git branch -d` and never forces.
///
/// Removed is only what Git proves integrated: a clean worktree without untracked files whose branch tip
/// is in the default branch (and, removed through `GitWorktrees.removeIfUntouched`, pushed to origin), or
/// whose content came in rewritten (rebase, cherry-pick, `…-on-main` release branches): merging it there
/// changes nothing (user rule 19.11.2026, `branch -D`).
/// Never the canonical checkout, never a branch outside `cockpit/` (and the release channel's own
/// candidate branches, loose only), never a worktree an open tile, a
/// live process or a reopen uses. Work that is not integrated is never removed: after a quiet day it
/// goes to the project's lead as one question per branch state.
enum CockpitWorktreeRetirementPlan {
    /// A worktree without an ended worker or a delivery waits this long before it counts as finished.
    static let removalQuiet: TimeInterval = 60 * 60
    /// Unintegrated work goes to the lead only after it rested this long.
    static let questionQuiet: TimeInterval = 24 * 60 * 60
    /// Bounds a pass: `worktree remove` of a large checkout can take a minute.
    static let worktreeRemovalsPerPass = 12
    static let branchPrefix = "cockpit/"
    /// Ignored folders of rebuilt output, on any level: `git worktree remove` may delete them. Any other
    /// ignored path (`.env`, `work/`, `dist/`, a nested agent worktree) keeps the worktree.
    static let disposableIgnored: Set<String> = [".build", ".swiftpm", "DerivedData", "node_modules", "xcuserdata"]

    enum Cleanliness: Equatable {
        case clean
        /// Tracked changes or untracked files.
        case changes
        /// An ignored path that is no disposable build output.
        case ignored(String)
    }

    static func isDisposable(_ ignoredPath: String) -> Bool {
        let parts = ignoredPath.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        return parts.last == ".DS_Store" || parts.contains(where: disposableIgnored.contains)
    }

    struct Worktree: Equatable {
        var path: String
        var branch: String?
        var head: String
        var locked = false
        var prunable = false
    }

    struct WorktreeFacts: Equatable {
        var worktree: Worktree
        var isCanonical = false
        /// nil: Git status unreadable.
        var clean: Cleanliness?
        /// Tip is in the local default branch or in origin's HEAD.
        var integrated = false
        /// Merging the branch into origin's HEAD (else the local default branch) leaves its tree unchanged.
        var contentIntegrated = false
        /// Tip is part of the candidate the release channel just delivered.
        var delivered = false
        /// A reported worker link names this branch.
        var workerEnded = false
        /// An open tile, a live process, a reopen or a running cleanup uses the folder.
        var owned = false
        /// The release queue still holds this branch.
        var enqueued = false
        /// Time since the last Git activity in the worktree (index, HEAD, reflog).
        var quietFor: TimeInterval = 0
    }

    struct BranchFacts: Equatable {
        var branch: String
        var tip: String
        /// In the default branch.
        var integrated = false
        /// In origin's HEAD (true without origin when integrated); nil when origin could not be read.
        var pushed: Bool? = false
        /// See `WorktreeFacts.contentIntegrated`; only computed when origin was readable.
        var contentIntegrated = false
        var enqueued = false
        var quietFor: TimeInterval = 0
        /// A candidate branch of the project's release channel (`release/candidate-…`).
        var releaseCandidate = false
        /// The channel's current candidate, not delivered or rejected yet.
        var releaseOpen = false
    }

    enum Verdict: Equatable {
        case remove
        case ask(String)
        case keep(String)
    }

    static func verdict(_ facts: WorktreeFacts) -> Verdict {
        let worktree = facts.worktree
        guard !facts.isCanonical else { return .keep("kanonischer Checkout") }
        guard let branch = worktree.branch, branch.hasPrefix(branchPrefix) else {
            return .keep("kein Cockpit-Branch")
        }
        guard !worktree.locked else { return .keep("Worktree gesperrt") }
        guard !worktree.prunable else { return .keep("Ordner fehlt; nur ein Prune nach Prüfung hilft") }
        guard !facts.owned else { return .keep("aktiver Owner") }
        guard !facts.enqueued else { return .keep("in der Release-Warteschlange") }
        guard let clean = facts.clean else { return .keep("Status nicht lesbar") }
        return verdict(facts, clean: clean)
    }

    private static func verdict(_ facts: WorktreeFacts, clean: Cleanliness) -> Verdict {
        switch clean {
        case .clean where facts.integrated || facts.contentIntegrated:
            guard facts.delivered || facts.workerEnded || facts.quietFor >= removalQuiet else {
                return .keep("integriert, aber jünger als 1 h und ohne Bericht")
            }
            return .remove
        case .clean:
            return unintegrated(facts.enqueued, quietFor: facts.quietFor, what: "ungemergte Commits")
        case .changes:
            return unintegrated(facts.enqueued, quietFor: facts.quietFor, what: "uncommittete Änderungen")
        case let .ignored(path):
            return unintegrated(facts.enqueued, quietFor: facts.quietFor, what: "ignorierte Dateien (\(path))")
        }
    }

    static func verdict(_ facts: BranchFacts) -> Verdict {
        guard facts.branch.hasPrefix(branchPrefix) || facts.releaseCandidate else {
            return .keep("kein Cockpit-Branch")
        }
        guard !facts.releaseOpen else { return .keep("laufender Release-Kandidat") }
        guard !facts.enqueued else { return .keep("in der Release-Warteschlange") }
        guard let pushed = facts.pushed else { return .keep("origin nicht lesbar") }
        if facts.integrated, pushed {
            return .remove
        }
        // Rewritten into origin (cherry-pick, rebase, release `…-on-main`): nothing of it is lost.
        if facts.contentIntegrated {
            return .remove
        }
        if facts.integrated {
            return .keep("Push nach origin offen")
        }
        guard !pushed else { return .keep("in origin, lokaler Default-Branch hinkt hinterher") }
        // A candidate branch is the channel's assembly, never a lead's task: kept without a question.
        guard !facts.releaseCandidate else { return .keep("Release-Kandidat nicht in origin") }
        return unintegrated(facts.enqueued, quietFor: facts.quietFor, what: "ungemergte Commits")
    }

    /// `git merge-tree --write-tree` answer: only a clean merge (exit 0) whose result tree is exactly the
    /// target's tree counts as a no-op; a conflict (exit 1), an error or another tree keeps the branch.
    static func mergeIsNoOp(status: Int32, output: String, targetTree: String) -> Bool {
        guard status == 0, !targetTree.isEmpty else { return false }
        return output.split(separator: "\n").first.map(String.init) == targetTree
    }

    /// A configured candidate prefix is used only as a plain ref path (no glob characters) with a folder
    /// and at least three characters of name after it, so `release/` or `mai` never list foreign branches.
    static func releasePrefix(_ configured: String) -> String? {
        let plain = configured.allSatisfy { $0.isLetter || $0.isNumber || "/-_.".contains($0) }
        let parts = configured.split(separator: "/", omittingEmptySubsequences: false)
        guard plain, parts.count >= 2, parts.dropLast().allSatisfy({ !$0.isEmpty }),
              (parts.last?.count ?? 0) >= 3, !configured.hasPrefix(branchPrefix) else { return nil }
        return configured
    }

    private static func unintegrated(_ enqueued: Bool, quietFor: TimeInterval, what: String) -> Verdict {
        guard !enqueued else { return .keep("in der Release-Warteschlange") }
        guard quietFor >= questionQuiet else { return .keep("\(what), seit weniger als 24 h ruhig") }
        return .ask(what)
    }

    /// `git worktree list --porcelain`: blocks separated by blank lines, the first is the main checkout.
    static func parseWorktrees(_ text: String) -> [Worktree] {
        var result: [Worktree] = []
        var current: Worktree?
        for line in text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if line.hasPrefix("worktree ") {
                current.map { result.append($0) }
                current = Worktree(path: String(line.dropFirst("worktree ".count)), head: "")
            } else if line.hasPrefix("HEAD ") {
                current?.head = String(line.dropFirst("HEAD ".count))
            } else if line.hasPrefix("branch refs/heads/") {
                current?.branch = String(line.dropFirst("branch refs/heads/".count))
            } else if line == "locked" || line.hasPrefix("locked ") {
                current?.locked = true
            } else if line == "prunable" || line.hasPrefix("prunable ") {
                current?.prunable = true
            }
        }
        current.map { result.append($0) }
        return result
    }

    /// Paths below which a process has its working directory (`lsof -Fn` output, lines `n<path>`).
    static func parseWorkingDirectories(_ text: String) -> Set<String> {
        Set(text.split(separator: "\n").compactMap { line in
            line.hasPrefix("n/") ? standardized(String(line.dropFirst())) : nil
        })
    }

    static func standardized(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// One question per project for the branch states not asked before; nil when nothing is new.
    static func leadQuestion(project: String, items: [(branch: String, tip: String, place: String, what: String)])
        -> String? {
        guard !items.isEmpty else { return nil }
        let shown = items.prefix(15).map { item in
            "• \(item.branch) @\(item.tip.prefix(8)) (\(item.place)): \(item.what)"
        }
        let more = items.count > shown.count ? ["… und \(items.count - shown.count) weitere"] : []
        let head = "[Cockpit] Aufräumen \(project): \(items.count) Task-Branch(es), die das Cockpit nicht abräumt, "
            + "seit mindestens 24 h ruhig und ohne aktiven Owner:"
        let tail = "Bitte integrieren (danach räumt das Cockpit Worktree und Branch selbst ab) oder bewusst "
            + "verwerfen. Das Cockpit löscht nichts davon und fragt je Stand nur einmal."
        return ([head] + shown + more + [tail]).joined(separator: "\n")
    }
}
