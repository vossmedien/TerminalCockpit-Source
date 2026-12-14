import CockpitInboxFeature
import Foundation

/// The account info rows for `cockpit_accounts` (ADR 0069): the app writes each account's
/// `AccountInfoSnapshot` agent export to "Session Insight/account-info.json" (AppShell
/// `AccountInfoPublisher`, same relative path). The helper passes each account's object on unchanged
/// under its ID, so the schema lives in one place, and adds nothing of its own.
extension DelegationMCPServer {
    /// Per lowercase account ID its info object; empty when the file is missing, unreadable or stale.
    func accountInfoRows(now: Date = Date()) -> [String: [String: Any]] {
        AccountInfoRows.read(file: AccountInfoRows.file(inbox: inbox), now: now)
    }
}

enum AccountInfoRows {
    static let relativePath = "Session Insight/account-info.json"
    static let maximumBytes = 512 * 1024
    /// The app rewrites the file at least every five minutes while it runs.
    static let maximumAge: TimeInterval = 15 * 60
    /// Never passed on, even if a future writer put it in: the agent export carries no address.
    static let withheldKeys: Set = ["email"]

    static func file(inbox: DelegationInbox) -> URL {
        inbox.directory.deletingLastPathComponent().appending(path: relativePath, directoryHint: .notDirectory)
    }

    static func read(file: URL, now: Date) -> [String: [String: Any]] {
        // Only a regular file: a pipe or device there would block the helper, a link point elsewhere.
        guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size <= maximumBytes,
              let data = try? Data(contentsOf: file) else { return [:] }
        return rows(data, now: now)
    }

    static func rows(_ data: Data, now: Date) -> [String: [String: Any]] {
        guard data.count <= maximumBytes,
              let document = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let stamp = document["written_at"] as? String,
              let writtenAt = ISO8601DateFormatter().date(from: stamp),
              // A stamp from the future would keep a file fresh for ever; a minute covers clock skew.
              (-60 ... maximumAge).contains(now.timeIntervalSince(writtenAt)),
              let accounts = document["accounts"] as? [[String: Any]]
        else { return [:] }
        var result: [String: [String: Any]] = [:]
        for account in accounts {
            guard let id = (account["account_id"] as? String)?.lowercased(), !id.isEmpty, id.utf8.count <= 200
            else { continue }
            result[id] = account.filter { !withheldKeys.contains($0.key) }
        }
        return result
    }
}
