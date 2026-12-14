import CryptoKit
import Foundation

/// Brings this build's PTY helper to the other Mac and keeps its host agent on it (ADR 0063).
/// Each helper lands in its own folder named by its SHA-256; a running host keeps its binary, and
/// the agent switches to a newer one only while no session runs there. `bin/current` always holds
/// the newest helper for relayed commands.
public struct RemoteHostProvisioner: Sendable {
    public let site: RemoteHostSite
    private let runner: RemoteCommandRunner

    public init(site: RemoteHostSite) {
        self.site = site
        runner = RemoteCommandRunner(site: site)
    }

    public func provision(helper: URL) throws {
        let data = try Data(contentsOf: helper)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined().prefix(16)
        let folder = site.remoteDirectory + "/bin/" + digest
        let present = try runner.remote(#"test -x "$1/TerminalCockpitPTYHost" && echo yes || echo no"#, [folder])
        if !present.hasPrefix("yes") {
            try runner.remote(
                """
                umask 022; mkdir -p "$1" && cat > "$1/.upload" && chmod 755 "$1/.upload" && \
                mv -f "$1/.upload" "$1/TerminalCockpitPTYHost"
                """,
                [folder], input: data,
            )
        }
        try runner.remote(Self.activateScript, [
            folder + "/TerminalCockpitPTYHost", site.remoteDirectory, site.remoteHostDirectory, site.launchAgentLabel,
            Self.plist(site: site, executable: folder + "/TerminalCockpitPTYHost"),
        ])
        if site.runsBuildsItself {
            // A missing shim only costs the worker a detour; it never stops a placement.
            _ = try? runner.remote(Self.buildShimScript, [Self.buildShim])
        }
    }

    /// `$1` the shim. Writes `~/bin/buildHost-run` and `~/bin/build-run` there, but never over a script
    /// that is not this shim.
    static let buildShimScript = """
    mkdir -p "$HOME/bin"
    for name in buildHost-run build-run; do
      f="$HOME/bin/$name"
      if [ -e "$f" ] && ! grep -q 'Terminal Cockpit build shim' "$f" 2>/dev/null; then continue; fi
      printf '%s\\n' "$1" > "$f.next" && chmod 755 "$f.next" && mv -f "$f.next" "$f"
    done
    """

    /// The rules send every heavy step through these tools on the development Mac; there they move it
    /// to this Mac. A worker here runs the step in place, in the worktree root like the real tools.
    static let buildShim = """
    #!/bin/sh
    # Terminal Cockpit build shim (ADR 0063): this Mac is the build host, the step runs here.
    while [ $# -gt 0 ] && [ "$1" != "--" ]; do
      case "$1" in
        --dry-run) echo "${0##*/}: this Mac is the build host; the step would run here" ; exit 0 ;;
        --selftest|--status|--prune*|--unlock*) exit 0 ;;
      esac
      shift
    done
    [ "${1:-}" = "--" ] && shift
    [ $# -gt 0 ] || { echo "usage: ${0##*/} [options] -- <command>" >&2; exit 2; }
    cd "$(git rev-parse --show-toplevel 2>/dev/null || pwd)" && exec "$@"
    """

    /// `$1` helper, `$2` site folder, `$3` host folder, `$4` label, `$5` plist. The current helper is
    /// replaced by rename; the agent is reloaded only when its host has no session.
    static let activateScript = """
    set -e
    mkdir -p "$2/bin/current"
    cp -f "$1" "$2/bin/current/.next" && mv -f "$2/bin/current/.next" "$2/bin/current/TerminalCockpitPTYHost"
    plist="$HOME/Library/LaunchAgents/$4.plist"
    if [ -f "$plist" ] && grep -qF "<string>$1</string>" "$plist"; then exit 0; fi
    running="$(TERMINAL_COCKPIT_PTY_HOST_DIR="$3" "$2/bin/current/TerminalCockpitPTYHost" list 2>/dev/null || true)"
    if printf '%s' "$running" | grep -q '"key"'; then exit 0; fi
    printf '%s' "$5" > "$plist.next" && mv -f "$plist.next" "$plist"
    launchctl bootout "gui/$(id -u)/$4" >/dev/null 2>&1 || true
    launchctl bootstrap "gui/$(id -u)" "$plist"
    """

    static func plist(site: RemoteHostSite, executable: String) -> String {
        func escaped(_ value: String) -> String {
            value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        }
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>Label</key><string>\(escaped(site.launchAgentLabel))</string>
        <key>ProgramArguments</key><array><string>\(escaped(executable))</string><string>serve</string></array>
        <key>EnvironmentVariables</key><dict>
        <key>HOME</key><string>\(escaped(NSHomeDirectory()))</string>
        <key>PATH</key><string>/usr/bin:/bin:/usr/sbin:/sbin</string>
        <key>TERMINAL_COCKPIT_PTY_HOST_DIR</key><string>\(escaped(site.remoteHostDirectory))</string>
        </dict>
        <key>RunAtLoad</key><false/>
        <key>ProcessType</key><string>Interactive</string>
        </dict></plist>
        """
    }
}
