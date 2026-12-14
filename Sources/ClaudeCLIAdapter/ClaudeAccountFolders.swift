import Foundation

/// The isolated Claude folders on disk (`Accounts/<ID>/ClaudeConfig`), listed or not. Removing an
/// account from the Cockpit's list keeps its folder with the conversations of its tiles (TC#102).
/// Synchronous file access: callers on the main actor run it detached.
public enum ClaudeAccountFolders {
    public static func identities(root: URL = ClaudeAuth.accountsDirectory(accountID: UUID())
        .deletingLastPathComponent().deletingLastPathComponent()) -> Set<UUID> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return Set(names.compactMap { name in
            guard let id = UUID(uuidString: name) else { return nil }
            let configuration = root.appending(path: name).appending(path: "ClaudeConfig", directoryHint: .isDirectory)
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: configuration.path, isDirectory: &isDirectory)
                && isDirectory.boolValue ? id : nil
        })
    }
}
