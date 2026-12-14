import Foundation

/// Claude Code asks once per folder whether to trust it and records the answer as
/// `projects[<path>].hasTrustDialogAccepted` in `.claude.json`. The Cockpit only starts Claude in
/// folders the user registered as projects and records that answer up front, so the start is not
/// blocked by a question a mistyped key could answer with "No, exit".
public enum ClaudeWorkspaceTrust {
    public static func trust(
        _ directory: URL, configurationDirectory: URL?,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
    ) {
        ClaudeIsolatedConfiguration.fileLock.lock()
        defer { ClaudeIsolatedConfiguration.fileLock.unlock() }
        let file = (configurationDirectory ?? home).appendingPathComponent(".claude.json")
        guard let data = try? Data(contentsOf: file),
              var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return }
        let path = directory.standardizedFileURL.path
        var projects = root["projects"] as? [String: Any] ?? [:]
        var project = projects[path] as? [String: Any] ?? [:]
        guard project["hasTrustDialogAccepted"] as? Bool != true else { return }
        project["hasTrustDialogAccepted"] = true
        projects[path] = project
        root["projects"] = projects
        guard let updated = try? JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .withoutEscapingSlashes],
        ) else {
            return
        }
        try? updated.write(to: file, options: .atomic)
    }
}
