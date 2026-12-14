import CryptoKit
import Foundation

/// A worker's worktree on the other Mac (ADR 0063): the same path, checked out from a bare
/// repository there. The branch goes there once before the start; the worker's commits come back
/// by `fetch` and a fast-forward of this Mac's worktree, after each commit and periodically. A tip
/// that cannot fast-forward, and the branch a worker switched to there, are kept here under
/// `refs/cockpit/remote/<site>/<branch>`. Uncommitted work comes as a snapshot ref.
public struct RemoteWorkspaceSync: Sendable {
    public struct Workspace: Codable, Equatable, Sendable {
        public let directory: String
        public let branch: String
        public let repository: String
        /// This Mac's shared git directory, which outlives the worktree.
        public let localRepository: String
    }

    public let site: RemoteHostSite
    private let runner: RemoteCommandRunner

    public init(site: RemoteHostSite) {
        self.site = site
        runner = RemoteCommandRunner(site: site)
    }

    /// The worktree's branch and the bare repository it belongs to on the other Mac.
    public func workspace(for directory: String) throws -> Workspace {
        let branch = try runner.git(["symbolic-ref", "--quiet", "--short", "HEAD"], in: directory)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let common = try runner.git(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: directory)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let root = URL(fileURLWithPath: common).deletingLastPathComponent()
        let digest = SHA256.hash(data: Data(root.path.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        let name = root.lastPathComponent.unicodeScalars
            .filter { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-") }
        return Workspace(
            directory: directory, branch: branch,
            repository: "\(site.repositoryDirectory)/\(String(String.UnicodeScalarView(name)))-\(digest).git",
            localRepository: common,
        )
    }

    /// Pushes the branch and checks it out at the same path there. A path that already exists
    /// there is refused before anything is pushed, and the push only fast-forwards, so no earlier
    /// remote work is ever overwritten.
    public func prepare(_ workspace: Workspace) throws {
        try runner.remote(Self.repositoryScript, [workspace.repository, Self.postCommitHook, workspace.directory])
        try runner.git([
            "push", "--quiet", "--no-verify", url(workspace), "HEAD:refs/heads/\(workspace.branch)",
        ], in: workspace.directory)
        shareReferences(workspace)
        try runner.remote(
            """
            set -e
            mkdir -p "$(dirname "$2")"
            git -C "$1" worktree prune
            git -C "$1" worktree add --quiet "$2" "$3"
            """,
            [workspace.repository, workspace.directory, workspace.branch],
        )
    }

    /// A worker continues other branches and compares with `origin`, so every branch of this Mac goes
    /// there too, and the last fetched `origin` state as `origin/*`; the GitHub remote and its token
    /// stay here. Branches only fast-forward: one a worker there moved on, or one checked out there,
    /// is refused and stays as it is. A refused branch never stops the start.
    func shareReferences(_ workspace: Workspace) {
        _ = try? runner.git([
            "push", "--quiet", "--no-verify", url(workspace),
            "refs/heads/*:refs/heads/*", "+refs/remotes/origin/*:refs/remotes/origin/*",
        ], in: workspace.directory)
    }

    /// Keeps uncommitted work there safe here too (delegation 3d7927fd): a commit of the whole worktree,
    /// untracked files included, built in a scratch index, so the worker's index and files stay as they
    /// are. It lands here as `refs/cockpit/remote-wip/<branch>`; a clean worktree removes that ref.
    public func snapshot(_ workspace: Workspace) throws {
        let output = try runner.remote(Self.snapshotScript, [workspace.directory, workspace.branch])
        let local = ["--git-dir", workspace.localRepository]
        let ref = "refs/cockpit/remote-wip/\(workspace.branch)"
        if output.contains("clean") {
            _ = try? runner.run("/usr/bin/git", local + ["update-ref", "-d", ref], label: "git update-ref")
            return
        }
        guard output.contains("snapshot") else { return }
        try runner.run(
            "/usr/bin/git", local + [
                "fetch", "--quiet", "--no-tags", "--no-write-fetch-head", url(workspace),
                "+refs/cockpit/wip/\(workspace.branch):\(ref)",
            ],
            label: "git fetch",
        )
    }

    /// `$1` worktree there, `$2` branch. Prints `clean`, `snapshot` or nothing (no worktree).
    static let snapshotScript = #"""
    cd "$1" 2>/dev/null || exit 0
    # No optional locks: the worker's own git commands in this tree must never meet our index.lock.
    if [ -z "$(git --no-optional-locks status --porcelain)" ]; then
      git update-ref -d "refs/cockpit/wip/$2" 2>/dev/null; echo clean; exit 0
    fi
    index="$(mktemp)" || exit 1
    trap 'rm -f "$index"' EXIT
    cp "$(git rev-parse --git-path index)" "$index" 2>/dev/null || true
    tree="$(GIT_INDEX_FILE="$index" git add -A >/dev/null 2>&1 && GIT_INDEX_FILE="$index" git write-tree)" || exit 1
    commit="$(git commit-tree "$tree" -p HEAD -m "Terminal Cockpit: uncommitted work on $2")" || exit 1
    git update-ref "refs/cockpit/wip/$2" "$commit" && echo snapshot
    """#

    /// True once removing the remote worktree loses nothing: nothing uncommitted there, the branch
    /// tip there is already reachable from a branch of this Mac's repository, and so is the tip of
    /// `head`, the other branch the worktree was last seen on (`Returned.head`), or it is saved here.
    public func isSettled(_ workspace: Workspace, head: String? = nil) throws -> Bool {
        let other = head == workspace.branch ? nil : head
        let report = try runner.remote(
            Self.settledScript, [workspace.directory, workspace.repository, workspace.branch, other ?? ""],
        )
        if let other {
            // No pull runs once the worktree here is gone; without this a tip never seen would wait forever.
            _ = try? fetch(other, from: url(workspace), in: workspace)
        }
        return try settled(workspace, report: report, from: url(workspace))
    }

    /// `$1` worktree there, `$2` bare repository, `$3` branch, `$4` the other branch it was seen on or
    /// empty. Prints `dirty …` for work a removal would lose, and the tips as `tip …` and `seen …`.
    static let settledScript = #"""
    if [ -d "$1" ]; then
      { git -C "$1" status --porcelain || echo unknown; } | head -n 1 | sed 's/^/dirty /'
      # Commits on a detached HEAD or another branch would not be in the branch tip.
      [ "$(git -C "$1" symbolic-ref -q HEAD)" = "refs/heads/$3" ] || echo "dirty head"
    fi
    git -C "$2" rev-parse --verify --quiet "refs/heads/$3" | sed 's/^/tip /'
    [ -z "$4" ] || git -C "$2" rev-parse --verify --quiet "refs/heads/$4" | sed 's/^/seen /'
    """#

    /// The part of `isSettled` on this Mac. The other branch stays in the bare repository when the
    /// worktree goes, but its record ends with it: a tip this Mac does not hold would be found by
    /// nobody again (delegation 02e46384), so it keeps the worktree's record alive.
    func settled(_ workspace: Workspace, report: String, from source: String) throws -> Bool {
        guard !report.contains("dirty ") else { return false }
        let lines = report.split(separator: "\n")
        if let seen = lines.first(where: { $0.hasPrefix("seen ") }) {
            guard holds(String(seen.dropFirst(5)), workspace, ["refs/heads", "refs/remotes", "refs/cockpit/remote"])
            else { return false }
        }
        guard let line = lines.first(where: { $0.hasPrefix("tip ") }) else { return true }
        try runner.run(
            "/usr/bin/git", ["--git-dir", workspace.localRepository] + [
                "fetch", "--quiet", "--no-tags", "--no-write-fetch-head", source, "refs/heads/\(workspace.branch)",
            ],
            label: "git fetch",
        )
        return holds(String(line.dropFirst(4)), workspace, ["refs/heads", "refs/remotes"])
    }

    /// True when a ref under `namespaces` of this Mac's repository reaches `commit`; a commit this Mac
    /// does not have is in none.
    private func holds(_ commit: String, _ workspace: Workspace, _ namespaces: [String]) -> Bool {
        let holders = try? runner.run(
            "/usr/bin/git",
            ["--git-dir", workspace.localRepository, "for-each-ref", "--count=1", "--contains", commit] + namespaces,
            label: "git for-each-ref",
        )
        return holders?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    /// Ends the remote worktree after this Mac removed its own (the worker's result is integrated).
    /// The saved copy of its branch goes too once a branch here holds it; a diverged tip stays.
    public func remove(_ workspace: Workspace) throws {
        try runner.remote(
            """
            git -C "$1" worktree remove --force "$2" 2>/dev/null || true
            git -C "$1" worktree prune
            git -C "$1" branch -D "$3" >/dev/null 2>&1 || true
            """,
            [workspace.repository, workspace.directory, workspace.branch],
        )
        forgetSaved(workspace)
    }

    func forgetSaved(_ workspace: Workspace) {
        let saved = Self.savedReference(site: site.name, branch: workspace.branch)
        guard holds(saved, workspace, ["refs/heads", "refs/remotes"]) else { return }
        _ = try? runner.run(
            "/usr/bin/git", ["--git-dir", workspace.localRepository, "update-ref", "-d", saved],
            label: "git update-ref",
        )
    }

    private func url(_ workspace: Workspace) -> String {
        "ssh://\(site.destination)\(workspace.repository)"
    }

    /// `$1` bare repository, `$2` its post-commit hook, `$3` the worktree path, which must not exist yet.
    static let repositoryScript = """
    set -e
    [ ! -e "$3" ] || { echo exists >&2; exit 3; }
    [ -d "$1" ] || { mkdir -p "$(dirname "$1")" && git init --quiet --bare "$1"; }
    printf '%s\\n' "$2" > "$1/hooks/post-commit" && chmod 755 "$1/hooks/post-commit"
    """

    /// Runs in the worker's own environment, which names the relay; it returns at once.
    static let postCommitHook = """
    #!/bin/sh
    if [ -n "$TERMINAL_COCKPIT_RELAY_EXECUTABLE" ]; then
      ( "$TERMINAL_COCKPIT_RELAY_EXECUTABLE" relay cockpit-sync </dev/null >/dev/null 2>&1 & )
    fi
    exit 0
    """
}

/// The way back for commits.
public extension RemoteWorkspaceSync {
    /// What the way back last saw there, kept with the session's record.
    struct Returned: Codable, Equatable, Sendable {
        /// The other branch the remote worktree was last seen on, when it left the recorded one.
        public var head: String?
        /// The recorded branch's tip there while it does not continue this Mac's branch (amend, rebase).
        public var divergedTip: String?

        public init(head: String? = nil, divergedTip: String? = nil) {
            self.head = head
            self.divergedTip = divergedTip
        }
    }

    /// Where a branch tip fetched from this site is kept on this Mac, whatever the local branch does.
    static func savedReference(site: String, branch: String) -> String {
        "refs/cockpit/remote/\(site)/\(branch)"
    }

    /// Keeps the branch the remote worktree stands on, when the worker left the recorded one, under
    /// `savedReference` and returns its name: commits there never reach the recorded branch (three
    /// workers lost their way back so). `seen` is the other branch of an earlier call.
    func keepOther(_ workspace: Workspace, seen: String?) throws -> String? {
        let head = try runner.remote(Self.headScript, [workspace.directory])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return keep(workspace, from: url(workspace), head: head.isEmpty ? nil : head, seen: seen)
    }

    /// `$1` worktree there. Prints its branch, or nothing without a worktree or on a detached HEAD.
    /// The full name is cut here: `--short` prints `heads/<branch>` when a tag has the same name.
    internal static let headScript = #"git -C "$1" symbolic-ref --quiet HEAD 2>/dev/null | sed 's|^refs/heads/||'"#

    /// The part of `keepOther` on this Mac: `source` is the bare repository. It is shared by every
    /// session of the project there, so only the named branches are fetched. `seen` comes once more,
    /// for a commit made just before the worker switched back. A branch that cannot come (no commit
    /// yet, deleted there) is not kept and never holds back the recorded one.
    internal func keep(_ workspace: Workspace, from source: String, head: String?, seen: String?) -> String? {
        if let seen, seen != head, seen != workspace.branch {
            _ = try? fetch(seen, from: source, in: workspace)
        }
        guard let head, head != workspace.branch, (try? fetch(head, from: source, in: workspace)) != nil
        else { return nil }
        return head
    }

    /// Brings the worker's commits on the recorded branch here. The local branch only fast-forwards,
    /// but the fetched tip also lands under `savedReference`: a rewritten branch is kept here and its
    /// tip returned instead of failing silently. Nil when the branch here holds everything.
    @discardableResult
    func pull(_ workspace: Workspace) throws -> String? {
        try advance(workspace, from: url(workspace))
    }

    internal func advance(_ workspace: Workspace, from source: String) throws -> String? {
        try fetch(workspace.branch, from: source, in: workspace)
        let saved = Self.savedReference(site: site.name, branch: workspace.branch)
        let tip = try runner.git(["rev-parse", "--verify", "--quiet", saved + "^{commit}"], in: workspace.directory)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if try isAncestor("HEAD", of: tip, in: workspace) {
            try runner.git(["merge", "--ff-only", "--quiet", tip], in: workspace.directory)
            return nil
        }
        // A tip behind this Mac's branch brings nothing; any other one is a rewritten branch.
        return try isAncestor(tip, of: "HEAD", in: workspace) ? nil : tip
    }

    /// Into this Mac's shared repository, so it also works once the worktree here is gone.
    internal func fetch(_ branch: String, from source: String, in workspace: Workspace) throws {
        try runner.run(
            "/usr/bin/git", [
                "--git-dir", workspace.localRepository, "fetch", "--quiet", "--no-tags", "--no-write-fetch-head",
                source, "+refs/heads/\(branch):\(Self.savedReference(site: site.name, branch: branch))",
            ],
            label: "git fetch",
        )
    }

    private func isAncestor(_ ancestor: String, of commit: String, in workspace: Workspace) throws -> Bool {
        do {
            try runner.git(["merge-base", "--is-ancestor", ancestor, commit], in: workspace.directory)
            return true
        } catch let error as RemoteCommandError where error.status == 1 {
            return false
        }
    }
}
