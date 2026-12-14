import Foundation
import SessionInsightFeature

extension DelegationMCPServer {
    /// Two OpenCode servers of one account can drive the same conversation (crossbinding analysis,
    /// finding N): the foreign one then sends that conversation's notes under its own tile. The sender
    /// is the helper's launch session, never an argument; a `cwd` inside another tile's linked worktree
    /// is refused and names both sides. The main checkout and the sender's own folder stay allowed.
    func requireOwnFolder(
        _ cwd: String?, sender: SessionInsightEntry, among entries: [SessionInsightEntry],
    ) throws {
        guard sessionID != nil, let cwd else { return }
        // Checkouts, not folders, decide: a tile may sit in any subfolder of its worktree.
        guard let root = Self.checkoutRoot(SessionInsightCaller.standardized(cwd)), root.linked,
              root.path != Self.checkoutRoot(SessionInsightCaller.standardized(sender.workingDirectory))?.path
        else { return }
        let owners = entries.filter {
            Self.checkoutRoot(SessionInsightCaller.standardized($0.workingDirectory))?.path == root.path
        }
        guard let owner = owners.first, !owners.contains(where: { $0.id.lowercased() == sender.id.lowercased() })
        else { return }
        throw NoteFolderError.foreign(cwd: cwd, owner: owner, sender: sender)
    }

    /// The checkout holding `folder`: the nearest `.git`. Only a linked worktree (`git worktree add`)
    /// has a `.git` file whose Git directory names a `commondir`; a main checkout with a separate Git
    /// directory or a submodule has none.
    static func checkoutRoot(_ folder: String) -> (path: String, linked: Bool)? {
        var url = URL(fileURLWithPath: folder, isDirectory: true)
        while url.path != "/" {
            let marker = url.appending(path: ".git")
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: marker.path, isDirectory: &isDirectory) {
                return (url.path, !isDirectory.boolValue && hasCommonDirectory(gitFile: marker))
            }
            url.deleteLastPathComponent()
        }
        return nil
    }

    private static func hasCommonDirectory(gitFile: URL) -> Bool {
        guard let line = try? String(contentsOf: gitFile, encoding: .utf8)
            .split(whereSeparator: \.isNewline).first, line.hasPrefix("gitdir:") else { return false }
        let path = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        let directory = path.hasPrefix("/") ? URL(fileURLWithPath: path)
            : gitFile.deletingLastPathComponent().appending(path: path)
        return FileManager.default.fileExists(atPath: directory.appending(path: "commondir").path)
    }
}

enum NoteFolderError: LocalizedError, Equatable {
    case foreign(cwd: String, owner: SessionInsightEntry, sender: SessionInsightEntry)

    var errorDescription: String? {
        switch self {
        case let .foreign(cwd, owner, sender):
            "NOTE_CWD_FOREIGN: Notiz abgewiesen; cwd \(cwd) ist der Worktree der Kachel \(owner.shortID) "
                + "(„\(owner.name)“), Absender ist die Kachel \(sender.shortID) (\(sender.workingDirectory)). "
                + "Diese Unterhaltung gehört vermutlich zu einer anderen Kachel. Nichts gesendet."
        }
    }
}
