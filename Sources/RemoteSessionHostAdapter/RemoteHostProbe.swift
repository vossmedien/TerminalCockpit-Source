import Foundation
import TerminalHostProtocol

/// What the other Mac reports right before a placement: its load, game mode, the agent's login
/// environment and whether the account is signed in there. One `ssh` call; nothing is changed.
public struct RemoteHostState: Equatable, Sendable {
    /// Share of CPU in use over one second, 0…1.
    public var cpuBusy: Double
    /// World of Warcraft runs: the Mac is playing, so it takes no new sessions.
    public var gameMode: Bool
    public var sessionCount: Int
    public var claudePath: String?
    public var opencodePath: String?
    public var path: String
    public var temporaryDirectory: String?
    public var accountSignedIn: Bool
    /// Of `RemoteHostProbe.requiredTools`, those the agent's login shell there does not find (TC#256).
    public var missingTools: [String]

    public init(
        cpuBusy: Double, gameMode: Bool, sessionCount: Int, claudePath: String?, path: String,
        temporaryDirectory: String?, accountSignedIn: Bool, opencodePath: String? = nil, missingTools: [String] = [],
    ) {
        self.cpuBusy = cpuBusy
        self.gameMode = gameMode
        self.sessionCount = sessionCount
        self.claudePath = claudePath
        self.path = path
        self.temporaryDirectory = temporaryDirectory
        self.accountSignedIn = accountSignedIn
        self.opencodePath = opencodePath
        self.missingTools = missingTools
    }
}

public struct RemoteHostProbe: Sendable {
    public let site: RemoteHostSite
    private let runner: RemoteCommandRunner

    public init(site: RemoteHostSite) {
        self.site = site
        runner = RemoteCommandRunner(site: site)
    }

    /// What every worker calls (its board and its pull requests): a host without one takes no worker (TC#256,
    /// 8753CFAA asked the user on light-host for want of both). Name and probe key.
    static let requiredTools = [("gh", "gh"), ("board-ticket", "board_ticket")]

    /// `$1` host folder, `$2` helper, `$3` Claude configuration folder or OpenCode home, `$4` runtime.
    /// Lines are `key=value`.
    static let script = #"""
    idle="$(top -l 2 -n 0 -s 10 | awk '/CPU usage/ {v=$7} END {sub("%","",v); print v}')"
    echo "idle=$idle"
    if pgrep -x "World of Warcraft" >/dev/null 2>&1; then echo game=1; else echo game=0; fi
    sessions="$(TERMINAL_COCKPIT_PTY_HOST_DIR="$1" "$2" list 2>/dev/null | grep -c '"key"' || true)"
    echo "sessions=$sessions"
    login="$(/bin/zsh -lc 'printf "%s\n%s\n%s\n%s\n%s\n%s" "$PATH" "$TMPDIR" "$(command -v claude)" \
      "$(command -v opencode)" "$(command -v gh)" "$(command -v board-ticket)"' 2>/dev/null)"
    echo "path=$(printf '%s' "$login" | sed -n 1p)"
    echo "tmp=$(printf '%s' "$login" | sed -n 2p)"
    claude="$(printf '%s' "$login" | sed -n 3p)"
    echo "claude=$claude"
    echo "opencode=$(printf '%s' "$login" | sed -n 4p)"
    echo "gh=$(printf '%s' "$login" | sed -n 5p)"
    echo "board_ticket=$(printf '%s' "$login" | sed -n 6p)"
    if [ "$4" = openCode ]; then
      # OpenCode keeps its sign-in in the home's own database; only rows are counted, nothing is read.
      rows="$(sqlite3 -readonly "$3/.local/share/opencode/opencode.db" \
        'select (select count(*) from credential) + (select count(*) from control_account)' 2>/dev/null)"
      if [ "${rows:-0}" -gt 0 ] 2>/dev/null; then echo login=1; else echo login=0; fi
    # The keychain is locked to SSH, so `claude auth status` cannot tell; a login records its account here.
    elif grep -q '"oauthAccount"' "$3/.claude.json" 2>/dev/null; then echo login=1; else echo login=0; fi
    """#

    public func state(configurationDirectory: String, runtime: RemoteRuntime = .claude) throws -> RemoteHostState {
        let output = try runner.remote(Self.script, [
            site.remoteHostDirectory, site.remoteRelayExecutable, configurationDirectory, runtime.rawValue,
        ])
        return Self.parse(output)
    }

    /// Whether the other Mac's host still runs the session under `key`. Only a host whose agent is
    /// not running counts as running nothing; any other unclear answer throws.
    public func isRunning(key: String) throws -> Bool {
        let output = try runner.remote(
            """
            out="$(TERMINAL_COCKPIT_PTY_HOST_DIR="$1" "$2" list 2>/dev/null)" && { printf '%s' "$out"; exit 0; }
            launchctl print "gui/$(id -u)/$3" 2>/dev/null | grep -q 'state = running' && exit 4
            printf '[]'
            """,
            [site.remoteHostDirectory, site.remoteRelayExecutable, site.launchAgentLabel],
        )
        let sessions = try JSONDecoder().decode([HostSessionInfo].self, from: Data(output.utf8))
        return sessions.contains { $0.key == key }
    }

    static func parse(_ output: String) -> RemoteHostState {
        var values: [String: String] = [:]
        for line in output.split(separator: "\n") {
            guard let separator = line.firstIndex(of: "=") else { continue }
            values[String(line[..<separator])] = String(line[line.index(after: separator)...])
        }
        let idle = values["idle"].flatMap(Double.init) ?? 0
        func nonEmpty(_ key: String) -> String? {
            values[key].flatMap { $0.isEmpty ? nil : $0 }
        }
        return RemoteHostState(
            cpuBusy: max(0, min(1, 1 - idle / 100)), gameMode: values["game"] == "1",
            sessionCount: values["sessions"].flatMap(Int.init) ?? 0, claudePath: nonEmpty("claude"),
            path: nonEmpty("path") ?? "/usr/bin:/bin:/usr/sbin:/sbin", temporaryDirectory: nonEmpty("tmp"),
            accountSignedIn: values["login"] == "1", opencodePath: nonEmpty("opencode"),
            // Not reported is not there: an old or cut-off answer takes no worker.
            missingTools: requiredTools.filter { nonEmpty($0.1) == nil }.map(\.0),
        )
    }
}
