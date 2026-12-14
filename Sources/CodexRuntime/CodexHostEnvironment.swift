import Foundation

/// What a Codex session hands the commands it runs (codex-cli 0.159): its sandbox and network
/// markers, its thread, its CI flag, shell snapshot state and the installer's `CODEX_MANAGED_*`.
/// A Cockpit started from inside such a session sheds them before it starts anything; `CODEX_HOME`,
/// `CODEX_SQLITE_HOME`, credentials and `CODEX_BINARY` are the user's configuration and stay.
public enum CodexHostEnvironment {
    static let prefixes = ["CODEX_SANDBOX", "CODEX_NETWORK_", "CODEX_SHELL_SNAPSHOT", "CODEX_MANAGED_"]
    static let names: Set = ["CODEX_THREAD_ID", "CODEX_CI", "CODEX_SESSION_ID"]

    /// Only a running Codex session sets these; without one nothing is inherited.
    static func hasSessionMarker(_ environment: [String: String]) -> Bool {
        environment.keys.contains { key in
            ["CODEX_THREAD_ID", "CODEX_SESSION_ID"].contains(key) || key.hasPrefix("CODEX_SANDBOX")
        }
    }

    public static func inheritedSessionKeys(in environment: [String: String]) -> [String] {
        guard hasSessionMarker(environment) else { return [] }
        return environment.compactMap { key, value in
            let inherited = names.contains(key) || prefixes.contains(where: key.hasPrefix)
                || (key == "AI_AGENT" && value.hasPrefix("codex"))
            return inherited ? key : nil
        }.sorted()
    }
}
