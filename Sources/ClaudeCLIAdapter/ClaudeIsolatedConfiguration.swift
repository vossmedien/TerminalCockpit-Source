import Foundation

/// An isolated account directory starts without Claude Code's first-run state. Claude 2.1.302 then
/// opens its theme/onboarding dialog, in bypass mode its warning dialog and for signed-in leads its
/// Claude-in-Chrome onboarding before any input, so a handed-over tile never becomes ready
/// (17.10.2026: 38 tiles). The Cockpit already chose the session's mode; it records these answers
/// before every start. The user's own `~/.claude` is never changed here. The dialog flags are
/// always set to true; an existing browser choice and every other key are kept, and a file is
/// only written when something changes.
///
/// `resumeReturnDismissed` is that dialog's "Don't ask me again": a session idle for 70 minutes with
/// 100,000 tokens otherwise resumes into "Resume from summary", which nobody answers for a lead
/// woken without a tile, and whose `❯` menu line reads as a draft and holds its input
/// (31.10.2026: lead D020F292, report 750635de). A lead keeps its whole conversation.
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
