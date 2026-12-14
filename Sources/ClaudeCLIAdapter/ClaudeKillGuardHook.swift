import Foundation

/// A `PreToolUse` hook on Bash in every Cockpit tile's settings (TC#126): it refuses kills by name or
/// pattern (`pkill`, `killall`, `xargs kill`, `kill $(pgrep …)`, `kill $(ps …)`). One agent's
/// `pkill -f "inhouse-run"` ended 44 tiles on 18.11.2026, because a pattern matches every process whose
/// command line contains the words, the other agents' tiles included. `kill <PID>` of a process the agent
/// started stays allowed.
///
/// A command word counts at the start of a line, after `;`, `&`, `|`, `(`, `{`, `!`, a backtick, `$(` or a
/// quote (`bash -c '…'`, `ssh host '…'`), also behind `sudo`, `nohup`, `env`, `command`, `exec`, `time`,
/// `nice`, `timeout`, variable assignments and a path. Loops over PIDs (`while read p; do kill $p`) stay
/// beyond a pattern check. A quoted mention such as `rg "pkill -f"` is refused as well; the agent
/// rephrases the search. Without `plutil` or a readable command the hook allows: it guards, it never
/// breaks Bash.
public enum ClaudeKillGuardHook {
    static let fileName = "kill-guard.sh"

    public static let reason = """
    Das Cockpit sperrt Prozess-Kills per Name oder Muster (pkill, killall, xargs kill, kill $(pgrep …)): \
    Sie treffen jede Claude-Kachel und jeden Agenten, deren Befehlszeile das Muster enthält. Beende nur \
    Prozesse, die du selbst gestartet hast, per konkreter PID: kill <PID>.
    """

    static var script: String {
        let output = #"{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","#
            + #""permissionDecisionReason":"\#(reason)"}}"#
        return #"""
        #!/bin/bash
        # cockpit-kill-guard (TC#126)
        input=$(cat)
        command -v plutil >/dev/null || exit 0
        cmd=$(printf '%s' "$input" | plutil -extract tool_input.command raw -o - - 2>/dev/null) || exit 0
        [ -n "$cmd" ] || exit 0
        start='(^|[;&|({!`"'"'"']|\$\()[[:space:]]*'
        path='([^[:space:];&|()`"'"'"']*/)?'
        runners='(sudo|nohup|command|exec|time|env|nice|timeout)'
        runner="$path$runners"'([[:space:]]+(-[^[:space:]]*|[0-9][^[:space:]]*))*[[:space:]]+'
        assignment='[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+'
        wrap="(($runner)|($assignment))*"
        by_name="$start$wrap$path"'(pkill|killall)([[:space:]]|$)'
        # Between xargs and kill only options, their values (`-n 1`, `-I PID`) and runners: `xargs grep kill`
        # searches.
        option='(-[IJLnPsRESda][[:space:]]+[^[:space:];&|]+|-[^[:space:]]*|[^[:space:][:alpha:];&|]+|'"$runners"')'
        by_xargs="$start$wrap$path"'xargs([[:space:]]+'"$option"')*[[:space:]]+'"$path"'kill([[:space:]]|$)'
        by_pgrep="$start$wrap$path"'kill[^;&|]*(\$\(|`)[[:space:]]*'"$path"'(pgrep|ps)([[:space:]]|$)'
        for pattern in "$by_name" "$by_xargs" "$by_pgrep"; do
          if printf '%s\n' "$cmd" | grep -Eq -- "$pattern"; then
            printf '%s\n' '\#(output)'
            exit 0
          fi
        done
        exit 0
        """#
    }

    /// The hook handler for `PreToolUse`, matching Bash only; the script is written into `directory`
    /// beside `hook.sh` when it changes.
    static func handler(directory: URL) throws -> [String: Any] {
        let url = directory.appending(path: fileName), data = Data(script.utf8)
        if (try? Data(contentsOf: url)) != data {
            try data.write(to: url, options: .atomic)
        }
        let command: [String: Any] = ["type": "command", "command": "bash \"\(url.path)\"", "timeout": 5]
        return ["matcher": "Bash", "hooks": [command]]
    }
}
