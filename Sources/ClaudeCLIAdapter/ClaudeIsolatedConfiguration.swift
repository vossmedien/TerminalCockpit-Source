import Foundation

public enum ClaudeIsolatedConfiguration {
    /// Serializes the Cockpit's own read-modify-write of Claude's files across parallel starts.
    /// Ceiling: one process-wide lock, and Claude itself can still rewrite the file meanwhile.
    static let fileLock = NSLock()

    public static func prepare(_ directory: URL?) {
        guard let directory else { return }
        fileLock.lock()
        defer { fileLock.unlock() }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Signed-in tiles in Don't Ask mode (project leads) otherwise stop at "Claude in Chrome extension
        // detected" (shown while `claudeInChromeDefaultEnabled` is absent). An absent decision gets that
        // dialog's own default, browser tools off; an existing choice is never changed.
        update(directory.appendingPathComponent(".claude.json")) {
            $0["hasCompletedOnboarding"] = true
            $0["hasCompletedClaudeInChromeOnboarding"] = true
            $0["resumeReturnDismissed"] = true
            if $0["claudeInChromeDefaultEnabled"] == nil {
                $0["claudeInChromeDefaultEnabled"] = false
            }
        }
        update(directory.appendingPathComponent("settings.json")) { $0["skipDangerousModePermissionPrompt"] = true }
    }

    private static func update(_ file: URL, _ change: (inout [String: Any]) -> Void) {
        var root: [String: Any] = [:]
        if FileManager.default.fileExists(atPath: file.path) {
            // An unreadable file stays untouched rather than being replaced by a reduced copy.
            guard let data = try? Data(contentsOf: file),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return }
            root = object
        }
        var changed = root
        change(&changed)
        guard !NSDictionary(dictionary: changed).isEqual(to: root) else { return }
        root = changed
        guard let data = try? JSONSerialization.data(
            withJSONObject: root, options: [.prettyPrinted, .withoutEscapingSlashes],
        ) else { return }
        try? data.write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
