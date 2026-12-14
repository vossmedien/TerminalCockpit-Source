import Foundation

/// What a project lead's Claude may do: read, inspect Git, coordinate through the Cockpit's tools and ask
/// the user; it changes no file, commits, deploys or runs a command with side effects, neither itself nor
/// through a subagent (ADR 0037). The vsmBooking lead gave two tasks to its own subagents and issued a TLS
/// certificate itself with `acme.sh --issue --dns dns_kas` (13.10.2026).
///
/// Claude Code 2.1.296: `dontAsk` turns every call that would need approval into a denial; reads in the
/// working directories, `Agent` and pre-approved tools run (permissions docs, "Don't ask mode"). Deny
/// rules hold in every mode and also bind subagents. Probed headless on 13.10.2026: `git status` ran,
/// `touch` was denied, Write and Edit were gone, `Agent(general-purpose)` was denied, an Explore agent
/// listed the files. Ceiling: a reading command missing here is denied too; it belongs on the list.
public enum ClaudeLeadPermissions {
    public static let mode = ClaudePermissionMode.dontAsk

    /// Tools that write or start work elsewhere, and the subagent types that write; `Explore` and `Plan`
    /// stay for reading. A call without a type runs `general-purpose`.
    public static let denied = [
        "Edit", "Write", "MultiEdit", "NotebookEdit", "Workflow", "EnterWorktree", "CronCreate", "RemoteTrigger",
        "Agent(general-purpose)", "Agent(fork)",
        // Reading commands that write a file: `git diff --output=…`, `git log --output …`.
        "Bash(git * --output*)",
        // A fetch that runs a command (`--upload-pack` or any unique abbreviation of it) or moves a
        // local branch; pushing stays the worker's and the guarded release path's, whatever a user
        // setting approves.
        "Bash(git fetch *--upl*)", "Bash(git fetch *:*)", "Bash(git push)", "Bash(git push *)",
        // `find` runs commands or deletes through its actions; `rg --pre` and `-z` start a program;
        // `sort -o` writes a file. The plain forms stay on the reading list.
        "Bash(find *-exec*)", "Bash(find *-execdir*)", "Bash(find *-ok*)", "Bash(find *-okdir*)",
        "Bash(find *-delete*)", "Bash(find *-fprint*)", "Bash(find *-fls*)",
        "Bash(rg *--pre*)", "Bash(rg *-z*)",
        "Bash(sort *-o*)", "Bash(sort *--output*)",
    ] + boardTicketPrograms.flatMap { ["Bash(\($0) set)", "Bash(\($0) set *)"] }

    /// Only the user's settings: a project's or a local `settings.json` may approve `Bash(npm run *)` and
    /// the like, which `dontAsk` would run. The Cockpit's own `--settings` still apply.
    public static let settingSources = ["user"]

    /// Reading commands, each as itself and with arguments. Only `*` after the subcommand: a wildcard
    /// before it would also approve options such as `git -c` (docs, "Has a wildcard before the rest").
    /// `find`, `rg` and `sort` carry their dangerous actions as separate deny rules above.
    static let readingCommands = [
        "git status", "git log", "git diff", "git show", "git rev-parse", "git ls-files", "git branch --list",
        "git worktree list", "git merge-base", "git blame", "git stash list", "git tag --list", "git describe",
        "git shortlog", "git ls-tree", "git cat-file", "git rev-list", "git for-each-ref", "git reflog show",
        "git grep",
        "ls", "pwd", "cat", "head", "tail", "wc", "rg", "grep", "jq", "sort", "uniq", "which", "file", "stat", "du",
        "find",
        "gh pr view", "gh pr list", "gh pr diff", "gh pr checks", "gh issue view", "gh issue list", "gh run view",
        "gh run list",
    ]

    /// `board-ticket` by name and by its path in the home directory, as roles and orders call it. `get` and
    /// `list` read the board for 1-4 GitHub points; a lead denied them listed the whole board instead
    /// (01.12.2026, TC#201). `set` writes the board: denied above, whatever a user setting approves.
    static var boardTicketPrograms: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return ["board-ticket", home.appending(path: ".local/bin/board-ticket").path]
    }

    static var boardTicketReadingCommands: [String] {
        boardTicketPrograms.flatMap { ["\($0) get", "\($0) list"] }
    }

    /// `-v` is an option: additional arguments could add, change or remove a remote; so could a
    /// branch option followed by `-D`. Leads checked their workers' branches against the remote and
    /// were denied (24.10.2026, 10 lead transcripts: `git fetch` 4 times, `git branch -a`). A fetch
    /// of the configured remotes only moves remote-tracking refs; with arguments it could run a
    /// command (`--upload-pack`), reach any host or drop tags (`-P`), so only these forms.
    static let exactReadingCommands = [
        "git remote -v", "git branch -a", "git branch -r", "git branch -vv", "git branch --show-current",
        "git fetch", "git fetch -q", "git fetch --all", "git fetch --all -q", "git fetch origin",
        "git fetch -q origin",
    ]

    /// Every Cockpit tool (receipts and campaign results included) and the reading commands.
    public static var allowed: [String] {
        ["mcp__\(ClaudeCockpitTools.serverName)__*"] + exactReadingCommands.map { "Bash(\($0))" }
            + (readingCommands + boardTicketReadingCommands).flatMap { ["Bash(\($0))", "Bash(\($0) *)"] }
    }

    /// The worker providers (`WorkerProvider` in AppShell) whose workers get a worktree
    /// `<project>-<provider>-<delegation>` beside the project folder (`GitWorktrees.plan`).
    static let workerWorktreeRuntimes = ["claude", "codex", "opencode", "deepseek"]

    /// Read rules for the worktrees of the lead's own workers; `//` marks an absolute path. A BetterIPTV
    /// lead could not read its triage worker's report in `BetterIPTV-claude-<id>/` and started no worker
    /// (TC#209, 03.12.2026). A pattern, not a list: worktrees appear after the lead starts. Another
    /// project's worktrees carry that project's name and stay outside. Read only, like every lead rule.
    public static func workerWorktreeReadRules(project: URL) -> [String] {
        let project = project.standardizedFileURL
        let name = project.lastPathComponent
        let parent = project.deletingLastPathComponent().path
        guard !name.isEmpty, name != "/", parent != "/" else { return [] }
        return workerWorktreeRuntimes.map { "Read(/\(parent)/\(name)-\($0)-*/**)" }
    }

    /// The lead's launch: no approval prompt, only the reading surface beside the Cockpit's tools.
    public static func apply(to request: inout ClaudeSessionLaunchRequest) {
        request.permissionMode = mode
        request.offersBypassPermissions = false
        request.allowedTools += allowed.filter { !request.allowedTools.contains($0) }
        request.disallowedTools = denied
        request.settingSources = settingSources
    }
}
