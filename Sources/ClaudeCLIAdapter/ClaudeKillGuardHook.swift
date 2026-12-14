import Foundation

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
