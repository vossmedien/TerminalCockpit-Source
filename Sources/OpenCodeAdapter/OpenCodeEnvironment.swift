import Foundation

/// The environment every OpenCode process of an account starts from: launch, device login, auth check
/// and model listing. An allowlist, not a denylist: a developer shell may hold `DEEPSEEK_API_KEY`,
/// `GITHUB_TOKEN`, `HF_TOKEN` or `CLOUDFLARE_API_TOKEN`; none of them may reach an account. The
/// account's own login lives in its home, and the home is set by the caller.
public enum OpenCodeEnvironment {
    /// Variables a process needs to run normally on macOS. Everything else is dropped.
    static let allowedNames: Set<String> = [
        "PATH", "HOME", "LANG", "LC_ALL", "LC_CTYPE", "LC_MESSAGES", "TERM", "TMPDIR",
        "USER", "LOGNAME", "SHELL", "TZ", "SSH_AUTH_SOCK", "GIT_SSH", "GIT_SSH_COMMAND",
        "DEVELOPER_DIR",
    ]

    public static func base(_ environment: [String: String]) -> [String: String] {
        environment.filter { allowedNames.contains($0.key) }
    }
}
