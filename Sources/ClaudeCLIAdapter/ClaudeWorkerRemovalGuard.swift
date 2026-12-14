import Foundation

/// A worker tile's early refusal of risky removals and kills (follow-up B to 9c53a58f, 21.11.2026).
/// Claude's own checks (`dangerousRemoval`, "can't be sure it read this command") ask even under
/// `bypassPermissions`, and nobody answers a worker's dialog; it hung 120 to 2148 s. `hook.sh` hands each
/// `PreToolUse` of a worker tile to this script, which refuses before Claude's check asks:
///
/// - `variable`: an `rm` target holds `$`, `${…}`, `$(…)` or backticks, or comes from `xargs` or
///   `find -exec` (Claude parses such an `rm` again before it runs, recursive or not);
/// - `outside`: a recursive `rm` (`-r`, `-R`, `--recursive`) target lies, after resolving `.` and `..` as
///   text, outside the worktree (`rootVariable`, else `CLAUDE_PROJECT_DIR`) and outside the hook payload's
///   `scratchpad_dir`, starts with `~`, is the worktree itself or a glob right below it, or leaves them
///   physically through a symlink; `find … -delete` start points and the repository of a `git clean` meet
///   the same check (review 23.11.2026, `ClaudeWorkerRemovalLexer.swift`);
/// - `inline`: a quoted word holds a recursive `rm`, or an `rm` with `$` (`sh -c '…'`, `ssh host '…'`,
///   `eval "…"`), a plain mention included, as the kill guard does;
/// - `kill`: a `kill` takes its PID from `$var`, `$!`, `$(…)` or backticks (the lead's evidence of
///   21.11.2026); the kill guard keeps `kill $PID` for other tiles.
///
/// It only refuses, never allows: what it lets through still meets Claude's own checks, and no
/// `CLAUDE_CODE_DISABLE_*` switch is set. Without `plutil` or a readable command it stays silent, so it
/// never breaks Bash. Every refusal adds a line to the tile's permission journal.
public enum ClaudeWorkerRemovalGuard {
    /// The launch marks a worker tile with these; a hook cannot be given other values by the agent's shell.
    public static let roleVariable = "TERMINAL_COCKPIT_TILE_ROLE"
    public static let rootVariable = "TERMINAL_COCKPIT_WORKER_ROOT"
    public static let workerRole = "worker"
    static let markVariables = [roleVariable, rootVariable]
    static let fileName = "worker-rm-guard.sh"
    /// Lexing is quadratic in BWK awk; 16 KB stay well inside the 5 s hook timeout under load (review 21.11.).
    static let maximumLexedLength = 16384

    /// Marks a delegated worker's launch, never a lead's: its hooks then deny bypass-proof dialogs at once
    /// and run this guard. A tile that is both counts as lead. The worktree is the launch directory.
    public static func mark(_ request: inout ClaudeSessionLaunchRequest, isWorker: Bool, isProjectLead: Bool) {
        guard isWorker, !isProjectLead else {
            markVariables.forEach { request.extraEnvironment.removeValue(forKey: $0) }
            return
        }
        request.extraEnvironment[roleVariable] = workerRole
        request.extraEnvironment[rootVariable] = request.workingDirectory.standardizedFileURL.path
    }

    public enum Verdict: String, CaseIterable, Sendable {
        case variable
        case outside
        case inline
        case kill
        case long

        /// The journal's reason column.
        public var journalReason: String {
            self == .kill ? "kill-guard-variable" : "rm-guard-\(rawValue)"
        }

        public var reason: String {
            let prefix = "Terminal Cockpit, Wächter für Worker: "
            let report = " Geht das nicht, lass die Löschung weg und melde sie deinem Lead per cockpit_note "
                + "(Ziel, Zweck). Umgehe die Sperre nicht über Skripte oder andere Werkzeuge."
            return switch self {
            case .variable:
                prefix + "rm mit unaufgelöstem Ziel ($VAR, ${…}, $(…), Backticks, xargs, find -exec) ist "
                    + "gesperrt, auch ohne -r; ist die Variable leer, trifft es / oder einen Oberordner. Nenne "
                    + "jedes Ziel als literalen absoluten Pfad in deinem Worktree oder Scratchpad." + report
            case .outside:
                prefix + "Rekursives rm, find -delete oder git clean außerhalb deines Worktrees und Scratchpads "
                    + "(auch über einen Symlink), rm auf den Worktree selbst, auf ~ oder auf einen Glob direkt "
                    + "im Worktree ist gesperrt. Lösche nur literale Pfade "
                    + "unterhalb deines Worktrees oder Scratchpads; den eigenen Worktree entfernst du mit "
                    + "git worktree remove." + report
            case .inline:
                prefix + "Rekursives rm oder rm mit $ in einer Inline-Shell (sh -c, bash -c, ssh host „…“, eval) "
                    + "oder in gequotetem Text ist gesperrt, weil sein Ziel erst später aufgelöst wird. Führe es "
                    + "als eigenen Befehl mit literalen absoluten Pfaden aus; nennt der Text es nur (Commit-"
                    + "Nachricht, Suche), formuliere ihn um. Löschungen auf anderen Rechnern meldest du dem Lead."
                    + report
            case .kill:
                prefix + "kill mit unaufgelöster PID ($VAR, $!, $(…), Backticks) ist gesperrt, weil die Prüfung "
                    + "nicht sieht, welchen Prozess es trifft. Gib die PID zuerst aus und beende den Prozess im "
                    + "nächsten Befehl mit kill <PID> als Zahl. Geht das nicht, melde es deinem Lead per "
                    + "cockpit_note."
            case .long:
                prefix + "Der Befehl ist zu lang oder nennt zu viele Ordner für die Prüfung und enthält "
                    + "rekursives rm, find -delete, git clean oder rm/kill mit $. "
                    + "Teile ihn in kurze Befehle mit literalen absoluten Pfaden bzw. PIDs auf." + report
            }
        }

        /// The hook's whole answer; one line without `'`, so the script prints it single-quoted.
        var output: String {
            ClaudePermissionRequest.hookJSON([
                "hookSpecificOutput": [
                    "hookEventName": "PreToolUse", "permissionDecision": "deny",
                    "permissionDecisionReason": reason,
                ],
            ])
        }
    }

    static var script: String {
        let verdicts = Verdict.allCases.map { "  \($0.rawValue)) why=\($0.journalReason); out='\($0.output)' ;;" }
            .joined(separator: "\n")
        return ##"""
        #!/bin/bash
        # cockpit-worker-rm-guard (follow-up B to 9c53a58f)
        input=$(cat)
        dir="${0%/*}"
        command -v plutil >/dev/null || exit 0
        field() { printf '%s' "$input" | plutil -extract "$1" raw -o - - 2>/dev/null; }
        [ "$(field tool_name)" = "Bash" ] || exit 0
        cmd=$(field tool_input.command) || exit 0
        # Quotes, backslashes, brackets and empty $() out first: r""m, \rm, r[m] and r$()m are rm to the shell.
        bare=$(printf '%s\n' "$cmd" | tr -d \'\"\\\\ | sed -e 's/[][]//g' -e 's/\$()//g')
        printf '%s\n' "$bare" | grep -Eq '(^|[^[:alnum:]_.-])(rm|kill|clean)([^[:alnum:]_.-]|$)|-delete' || exit 0
        if [ "${#cmd}" -gt \##(maximumLexedLength) ]; then
          # Too long to lex within the hook's 5 s: only the raw patterns, conservatively.
          code=""
          printf '%s\n' "$bare" | grep -Eq 'rm[[:space:]]+(-[^[:space:]]*[[:space:]]+)*(-[A-Za-z]*[rR]|--r)' \
            && code=long
          printf '%s\n' "$bare" | grep -Eq '(rm|kill)[[:space:]][^;&|]*[$`]' && code=long
          printf '%s\n' "$bare" | grep -Eq -- '-delete([[:space:];&|)]|$)|git[[:space:]]+([^;&|]*[[:space:]])?clean' \
            && code=long
        else
          code=$(printf '%s\n' "$cmd" | RM_GUARD_CWD="$(field cwd)" RM_GUARD_SCRATCH="$(field scratchpad_dir)" \
            RM_GUARD_ROOT="${\##(rootVariable):-$CLAUDE_PROJECT_DIR}" awk '\##(lexer)')
        fi
        case "$code" in
        \##(verdicts)
          *) exit 0 ;;
        esac
        printf '%s\n' "$out"
        tile=$(printf '%s' "$\##(ClaudeUsageBridge.tileVariable)" | tr -cd 'A-Fa-f0-9-')
        [ -n "$tile" ] || exit 0
        (umask 077; printf '%s %s Bash deny %s\n' "$(date +%s)" "$(uuidgen | tr 'A-Z' 'a-z')" "$why" \
          >> "$dir/\##(ClaudePermissionRequest.journalPrefix)$tile.log")
        exit 0
        """##
    }

    /// Written beside `hook.sh` when they change (the guard and the worker's deny answer); `hook.sh` runs
    /// and reads them, so no new hook command (and no new remote relay number) comes with them.
    static func install(directory: URL) throws {
        let files = [
            fileName: script,
            ClaudePermissionRequest.workerDenyFileName: ClaudePermissionRequest.workerDenyOutput + "\n",
        ]
        for (name, text) in files {
            let url = directory.appending(path: name), data = Data(text.utf8)
            if (try? Data(contentsOf: url)) != data {
                try data.write(to: url, options: .atomic)
            }
        }
    }

    /// `hook.sh`'s part for `PreToolUse`: only a tile the launch marked as worker runs the guard.
    static let hookFragment = """
    if [ "$event" = "PreToolUse" ] && [ "${\(roleVariable):-}" = "\(workerRole)" ] && [ -f "$dir/\(fileName)" ]; then
      printf '%s' "$input" | bash "$dir/\(fileName)"
      exit 0
    fi
    """
}
