import ClaudeCLIAdapter
import CodexRuntime
import Darwin
import Foundation
import OSLog

/// A tile may quit and start the Cockpit again from inside its own session, which the user allows;
/// the new Cockpit then inherits that session's markers (on 29.09.2026 eleven `CLAUDE_*` variables,
/// its messaging socket and token among them, and `GIT_EDITOR=true` of its Bash tool). It sheds them
/// before it starts anything, so no login shell, helper or tile sees them, and logs which names it
/// dropped, never their values. Without a session's markers it changes nothing.
public enum CockpitEnvironmentScrub {
    private static let logger = Logger(subsystem: "de.exampleorg.TerminalCockpit", category: "environment")

    /// The inherited session variables of Claude Code and Codex in `environment`.
    static func inheritedKeys(in environment: [String: String]) -> [String] {
        Set(ClaudeHostEnvironment.inheritedSessionKeys(in: environment)
            + CodexHostEnvironment.inheritedSessionKeys(in: environment)).sorted()
    }

    /// Removes them from this process's environment; returns their names. A temporary folder of
    /// the session goes back to the user's own, as launchd sets it for an app.
    @discardableResult
    public static func run() -> [String] {
        let keys = inheritedKeys(in: ProcessInfo.processInfo.environment)
        guard !keys.isEmpty else { return [] }
        for key in keys {
            unsetenv(key)
        }
        if keys.contains("TMPDIR"), let own = userTemporaryDirectory() {
            setenv("TMPDIR", own, 1)
        }
        let names = keys.joined(separator: ", ")
        logger.notice("dropped \(keys.count) inherited session variables: \(names, privacy: .public)")
        return keys
    }

    private static func userTemporaryDirectory() -> String? {
        let length = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
        guard length > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: length)
        guard confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, length) > 0 else { return nil }
        return String(bytes: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, encoding: .utf8)
    }
}
