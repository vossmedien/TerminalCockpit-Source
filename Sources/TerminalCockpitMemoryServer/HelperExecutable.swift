import Darwin
import Foundation

/// The helper binary this process was started from. A stdio helper lives as long as its agent
/// session, so a later app install replaces the file on disk while this process keeps serving the
/// old code. `HelperHandover` normally continues in the new build at the next message; when that is
/// impossible (unsigned or foreign file, missing app, oversized backlog) the old process must not
/// pass for current, so it names the condition on every answer instead of failing with a refusal of
/// the old rules that looks like a binding error.
struct HelperExecutable: Equatable {
    let path: String?
    let launched: FileIdentity?

    /// Device, inode, size and modification time: an install that replaces the file changes them.
    struct FileIdentity: Equatable {
        let device: Int32, inode: UInt64, size: Int64, seconds: Int, nanoseconds: Int

        init?(path: String) {
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            device = info.st_dev; inode = info.st_ino; size = info.st_size
            seconds = info.st_mtimespec.tv_sec; nanoseconds = info.st_mtimespec.tv_nsec
        }
    }

    static let running = HelperExecutable(path: Bundle.main.executablePath)

    init(path: String?) {
        self.path = path
        launched = path.flatMap(FileIdentity.init(path:))
    }

    /// True once the file this helper started from was replaced or removed.
    var isReplaced: Bool {
        guard let path, let launched else { return false }
        return FileIdentity(path: path) != launched
    }

    static let outdatedNotice = """
    HELPER_OUTDATED: Dieser Terminal-Cockpit-MCP-Helper läuft noch aus einem inzwischen ersetzten App-Build \
    und kann veraltete Regeln anwenden. MCP-Server neu verbinden (Claude Code: /mcp → terminal-cockpit → \
    Reconnect; Codex: Session neu starten) und denselben Aufruf mit derselben request_id wiederholen.
    """

    static let catalogNotice = """
    HELPER_CATALOG_CHANGED: Dieser Aufruf lief bereits im neuen App-Build des Terminal-Cockpit-MCP-Helpers, \
    aber die Werkzeugliste dieses Clients stammt noch aus dem alten Build. Neue oder geänderte Werkzeuge \
    erscheinen erst nach erneutem Abruf der Liste (Claude Code lädt sie selbst neu; Codex: Session neu starten).
    """

    /// Puts the notice first and keeps the original answer, so a refusal of old rules stays visible.
    func marked(_ result: [String: Any]) -> [String: Any] {
        guard isReplaced else { return result }
        var marked = result
        let content = result["content"] as? [[String: Any]] ?? []
        marked["content"] = [["type": "text", "text": Self.outdatedNotice]] + content
        return marked
    }
}

/// A helper started without the account its MCP configuration must pass.
enum HelperBindingError: LocalizedError, Equatable {
    case accountMissing

    var errorDescription: String? {
        "HELPER_ACCOUNT_MISSING: Dieser MCP-Helper wurde ohne TERMINAL_COCKPIT_ACCOUNT_ID gestartet. Die "
            + "MCP-Konfiguration des Agenten muss ein Cockpit-Konto setzen; danach den MCP-Server neu verbinden."
    }
}
