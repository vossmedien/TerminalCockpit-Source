import Foundation

/// A delegated worker starts with a compact rule profile instead of the user's large global
/// instruction file; project instructions (AGENTS.md/CLAUDE.md in the worktree) still load.
///
/// Mechanism: Claude Code's `claudeMdExcludes` setting, passed for this session only via `--settings`,
/// skips the user memory file `<config dir>/CLAUDE.md` (code.claude.com/docs/en/settings-reference).
/// Probed with Claude Code 2.1.302 on 17.10.2026: the exclusion matches the path Claude discovers
/// (the config directory's `CLAUDE.md`, not a symlink's target), while the project AGENTS.md and
/// the auto-memory stay loaded. `--setting-sources` would also drop the user's settings and hooks.
public enum ClaudeWorkerRules {
    /// The worker profile; nil only if it were empty, and then the global rules stay.
    public static let profile: String? = {
        let text = profileText.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }()

    /// The user memory file Claude Code reads for this configuration directory (nil: `~/.claude`).
    public static func userInstructionFile(configurationDirectory: URL?) -> String {
        let directory = configurationDirectory?.standardizedFileURL
            ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude", directoryHint: .isDirectory)
        return directory.appending(path: "CLAUDE.md").standardizedFileURL.path
    }

    /// Adds the profile and excludes the user's global file; without a profile nothing changes, so a
    /// worker never runs without rules.
    public static func apply(
        to request: inout ClaudeSessionLaunchRequest, configurationDirectory: URL?, profile: String? = profile,
    ) {
        guard let profile else { return }
        request.addSystemInstruction(profile)
        excludeUserInstructions(from: &request, configurationDirectory: configurationDirectory)
    }

    /// Skips the user's global file for this session only; any role with its own complete profile (worker,
    /// and a lead with its role file, D2b) uses it.
    public static func excludeUserInstructions(
        from request: inout ClaudeSessionLaunchRequest, configurationDirectory: URL?,
    ) {
        request.settings = excludingUserInstructions(
            request.settings, file: userInstructionFile(configurationDirectory: configurationDirectory),
        )
    }

    /// Merges the exclusion into the session's `--settings` JSON and keeps every other key.
    public static func excludingUserInstructions(_ settings: String?, file: String) -> String? {
        let parsed = settings.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) }
        // Unparsable settings stay as they are; dropping them would lose the usage bridge.
        if settings != nil, parsed as? [String: Any] == nil {
            return settings
        }
        var object = parsed as? [String: Any] ?? [:]
        var excludes = object["claudeMdExcludes"] as? [String] ?? []
        if !excludes.contains(file) {
            excludes.append(file)
        }
        object["claudeMdExcludes"] = excludes
        guard let data = try? JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes],
        ) else { return settings }
        return String(bytes: data, encoding: .utf8) ?? settings
    }
}
